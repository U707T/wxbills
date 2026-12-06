import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wxbills/src/data/app_dirs.dart';
import 'package:wxbills/src/data/export.dart';
import 'package:wxbills/src/data/store.dart';
import 'package:wxbills/src/model/bill.dart';

import 'support/temp_cleanup.dart';

Bill bill(
  String id,
  int? cents, {
  String name = '',
  String note = '',
  bool manual = false,
  bool deleted = false,
  int fileModified = 1700000000000,
  String thumb = '',
  String photo = '',
}) => Bill(
  id: id,
  name: name.isEmpty ? '$id.png' : name,
  path: '/album/$id.png',
  amountCents: cents,
  confidence: manual ? 1 : 0.9,
  manual: manual,
  fileModified: fileModified,
  importedAt: fileModified,
  updatedAt: fileModified,
  note: note,
  deleted: deleted,
  thumb: thumb,
  photo: photo,
);

void main() {
  group('ledgerCsv（纯函数）', () {
    test('带 UTF-8 BOM、CRLF 与表头，金额按元文本导出', () {
      final csv = ledgerCsv([bill('a', 2450)]);
      expect(csv.startsWith('\uFEFF'), isTrue, reason: '不带 BOM 时 Excel 中文会乱码');
      final lines = csv.split('\r\n');
      expect(
        lines[0].substring(1),
        '"id","名称","金额","备注","文件时间","是否手动","是否墓碑"',
      );
      expect(lines[1], contains('"a"'));
      expect(lines[1], contains('"24.50"'));
      expect(lines[1].endsWith('"否","否"'), isTrue);
      // 最后一行是空串（结尾的 CRLF）
      expect(lines.last, isEmpty);
    });

    test('引号 / 逗号 / 换行被转义，列不会被撑开', () {
      final csv = ledgerCsv([
        bill('a', 100, name: 'x,y.png', note: '客户, "A"\n第二行'),
      ]);
      final line = csv.split('\r\n')[1];
      expect(line, contains('"x,y.png"'));
      expect(line, contains('"客户, ""A""\n第二行"'));
    });

    test('Excel 公式注入防护：= + - @ 开头的单元格加前导单引号按文本处理', () {
      final csv = ledgerCsv([
        bill('a', 2450, name: '=cmd.png', note: '@SUM(A1)'),
        bill('b', 100, name: '+1.png', note: '-2+3'),
      ]);
      final lines = csv.split('\r\n');
      expect(lines[1], contains('"\'=cmd.png"'));
      expect(lines[1], contains('"\'@SUM(A1)"'));
      expect(lines[2], contains('"\'+1.png"'));
      expect(lines[2], contains('"\'-2+3"'));
      expect(lines[1], contains('"24.50"'), reason: '正常金额不能被误加前缀');
    });

    test('未识别金额留空；墓碑也导出并标出来', () {
      final csv = ledgerCsv([
        bill('a', null, deleted: true, fileModified: 0),
      ]);
      expect(csv, contains('"a","a.png","","",'),
          reason: '金额与备注都应该是空单元格');
      expect(csv, contains('"否","是"'), reason: '手动=否、墓碑=是');
      expect(csv, contains('"","否","是"'), reason: '文件时间为 0 时留空');
    });

    test('按文件时间升序，输出稳定', () {
      final csv = ledgerCsv([
        bill('b', 200, fileModified: 2000),
        bill('a', 100, fileModified: 1000),
      ]);
      final lines = csv.split('\r\n');
      expect(lines[1], contains('"a"'));
      expect(lines[2], contains('"b"'));
    });
  });

  group('LedgerExporter（写入 export/）', () {
    test('导出 CSV：落在 export/，内容与纯函数一致，且不改账本', () async {
      final tmp = await Directory.systemTemp.createTemp('wxbills_export');
      final dirs = AppDirs(Directory('${tmp.path}/data'));
      await dirs.ensure();
      final store = BillStore(dirs);
      await store.load();
      store.put(bill('a', 2450, note: '客户A'));
      await store.save();
      final beforeRevision = store.revision;
      final beforeData = await dirs.dataFile.readAsString();

      final exporter = LedgerExporter(
        dirs,
        now: () => DateTime(2026, 12, 6, 15, 30, 5),
      );
      final result = await exporter.exportCsv(store.allIncludingDeleted);

      expect(result.ok, isTrue);
      expect(result.path, endsWith('wxbills-20261206-153005.csv'));
      final file = File(result.path);
      expect(await file.exists(), isTrue);
      // Dart 的 UTF-8 解码会自动去掉开头的 BOM，所以 BOM 必须按字节验：
      // Excel 认的就是文件开头那 3 个字节。
      final bytes = await file.readAsBytes();
      expect(bytes.take(3).toList(), [0xEF, 0xBB, 0xBF],
          reason: '缺 BOM 时 Excel 打开中文会乱码');
      final text = await file.readAsString();
      expect(text, ledgerCsv(store.allIncludingDeleted).substring(1));
      expect(text, contains('客户A'));
      // 导出必须是纯读：账本版本、data.json 都不能变
      expect(store.revision, beforeRevision);
      expect(await dirs.dataFile.readAsString(), beforeData);

      await deleteTempDirectory(tmp);
    });

    test('同一秒导出两次不会互相覆盖', () async {
      final tmp = await Directory.systemTemp.createTemp('wxbills_export2');
      final dirs = AppDirs(Directory('${tmp.path}/data'));
      await dirs.ensure();
      final exporter = LedgerExporter(
        dirs,
        now: () => DateTime(2026, 12, 6, 15, 30, 5),
      );
      final first = await exporter.exportCsv([bill('a', 100)]);
      final second = await exporter.exportCsv([bill('a', 100)]);
      expect(first.ok && second.ok, isTrue);
      expect(second.path, isNot(first.path));
      expect(await File(second.path).exists(), isTrue);
      await deleteTempDirectory(tmp);
    });

    test('导出备份：data.json + 被引用缩略图 + 清单', () async {
      final tmp = await Directory.systemTemp.createTemp('wxbills_backup');
      final dirs = AppDirs(Directory('${tmp.path}/data'));
      await dirs.ensure();
      final store = BillStore(dirs);
      await store.load();
      final b = bill('a', 2450, thumb: 'a.jpg', photo: 'a.png');
      store.put(b);
      await store.save();
      // 造一张被引用的缩略图（同步下来的副本）
      await dirs.thumbDir.create(recursive: true);
      await dirs.thumbFile('a.jpg').writeAsBytes([1, 2, 3, 4]);

      final exporter = LedgerExporter(
        dirs,
        now: () => DateTime(2026, 12, 6, 15, 30, 5),
      );
      final result = await exporter.exportBackup(store.allIncludingDeleted);

      expect(result.ok, isTrue);
      final backup = Directory(result.path);
      expect(await File('${backup.path}/data.json').exists(), isTrue,
          reason: '备份必须有 data.json 原件');
      expect(await File('${backup.path}/thumbs/a.jpg').exists(), isTrue,
          reason: '被引用的缩略图要复制进备份');
      final manifest = await File('${backup.path}/files.txt').readAsString();
      expect(manifest, contains('data.json\t已复制'));
      expect(manifest, contains('thumbs/a.jpg\t缩略图\t已复制'));
      expect(manifest, contains('media/a.png\t原图副本'));
      // data.json 内容必须与原文件一字不差（原样复制，不重新序列化）
      final src = await dirs.dataFile.readAsString();
      final copy = await File('${backup.path}/data.json').readAsString();
      expect(copy, src);

      await deleteTempDirectory(tmp);
    });
  });
}
