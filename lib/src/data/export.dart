import 'dart:io';

import 'package:path/path.dart' as p;

import '../model/bill.dart';
import 'app_dirs.dart';

/// 一次导出的结果。
class ExportResult {
  const ExportResult({required this.ok, this.path = '', this.message = ''});

  final bool ok;

  /// 导出成功时的完整路径（CSV 是文件，备份是目录）。
  final String path;
  final String message;

  static ExportResult failure(String message) =>
      ExportResult(ok: false, message: message);
}

/// 账本 → CSV 文本（纯函数，便于单测）。
///
/// 为什么带 UTF-8 BOM、用 CRLF：这两个都是为了 **Excel**。不带 BOM 时 Excel
/// 会按系统编码打开、中文全部乱码；只给 `\n` 时 Windows 记事本/Excel 会挤成一行。
/// 字段一律加引号并转义内部引号，备注里的逗号、换行不会把列错开。
///
/// 列与报告一致：id、名称、金额、备注、文件时间、是否手动、是否墓碑。
/// 金额是「元」的十进制文本（`24.5`），未识别留空；墓碑也导出并标出来，
/// 这样「账本里一共出现过哪些记录」是完整可核对的。
String ledgerCsv(Iterable<Bill> bills) {
  final sorted = bills.toList()
    ..sort((a, b) {
      final t = a.fileModified.compareTo(b.fileModified);
      return t != 0 ? t : a.id.compareTo(b.id);
    });
  final buf = StringBuffer('\uFEFF');
  buf.write(
    ['id', '名称', '金额', '备注', '文件时间', '是否手动', '是否墓碑']
        .map(_csvCell)
        .join(','),
  );
  buf.write('\r\n');
  for (final b in sorted) {
    buf.write([
      b.id,
      b.name,
      b.amountCents == null ? '' : Bill.formatCents(b.amountCents!),
      b.note,
      formatExportTime(b.fileModified),
      b.manual ? '是' : '否',
      b.deleted ? '是' : '否',
    ].map(_csvCell).join(','));
    buf.write('\r\n');
  }
  return buf.toString();
}

String _csvCell(String value) {
  // Excel 公式注入防护：以 `= + - @`（以及制表符/回车）开头的单元格会被 Excel
  // 当成公式执行。文件名与备注都来自用户输入/相册，导出前加一个前导单引号
  // 强制按文本读取（文件里会多出一个 `'`，但 Excel 显示时不会）。
  final guarded = _needsFormulaGuard(value) ? "'$value" : value;
  return '"${guarded.replaceAll('"', '""')}"';
}

bool _needsFormulaGuard(String value) {
  if (value.isEmpty) return false;
  switch (value.codeUnitAt(0)) {
    case 0x3D: // =
    case 0x2B: // +
    case 0x2D: // -
    case 0x40: // @
    case 0x09: // tab
    case 0x0D: // CR
      return true;
  }
  return false;
}

/// 导出用的时间文本（本地时区，秒级）。
String formatExportTime(int ms) {
  if (ms <= 0) return '';
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  String two(int v) => v < 10 ? '0$v' : '$v';
  return '${d.year}-${two(d.month)}-${two(d.day)} '
      '${two(d.hour)}:${two(d.minute)}:${two(d.second)}';
}

/// 把账本导出到数据目录下的 `export/`。
///
/// 刻意**不碰**账本本身：不调用 `store.save()`、不清理 `thumbs/`/`media/`。
/// 导出是纯读操作，唯一的写就是 `export/` 里的产物——否则「只想导出一份」
/// 反而可能改动账本或删掉图片，代价完全不对等。
///
/// 不导出到 `copy/`：那个目录会被 [copy_plan] 的 7 天清理顺手删掉，
/// 用户报税/对账用的文件不该突然消失。
class LedgerExporter {
  LedgerExporter(this.dirs, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final AppDirs dirs;
  final DateTime Function() _now;

  /// 导出 CSV（含墓碑，供 Excel 对账）。
  Future<ExportResult> exportCsv(Iterable<Bill> bills) async {
    try {
      await dirs.exportDir.create(recursive: true);
      final file = await _uniqueFile(
        dirs.exportDir,
        'wxbills-${_stamp()}.csv',
      );
      await file.writeAsString(ledgerCsv(bills), flush: true);
      return ExportResult(
        ok: true,
        path: file.path,
        message: '已导出 CSV：${file.path}',
      );
    } catch (e) {
      return ExportResult.failure('导出 CSV 失败：$e');
    }
  }

  /// 导出一份**离线可读**的账本备份目录：`data.json` + 被引用的缩略图 + 清单。
  ///
  /// 只复制缩略图（256px，几十 KB 一张），不复制 `media/` 原图副本：
  /// 原图本来就在相册里（本机原图不动），同步副本也能从网盘再拉一次；
  /// 把几百 MB 原图塞进备份目录反而会让「换机保底」这一步变慢变脆。
  /// 清单里仍然列出所有 `media/` 引用，方便核对缺了哪些。
  Future<ExportResult> exportBackup(Iterable<Bill> bills) async {
    try {
      final list = bills.toList();
      await dirs.exportDir.create(recursive: true);
      final dir = await _uniqueDir(
        dirs.exportDir,
        'wxbills-backup-${_stamp()}',
      );
      await dir.create(recursive: true);

      // 1) 原样复制 data.json（绝不重新序列化：备份要能证明「当时文件是什么样」）
      var dataLine = 'data.json\t不存在（还没有落盘过数据）';
      if (await dirs.dataFile.exists()) {
        await dirs.dataFile.copy(p.join(dir.path, 'data.json'));
        dataLine = 'data.json\t已复制\t${await dirs.dataFile.length()} 字节';
      }

      // 2) 被记录引用的缩略图：复制到备份目录的 thumbs/ 里
      final thumbDir = Directory(p.join(dir.path, 'thumbs'));
      final manifest = <String>[
        '# wxbills 数据备份',
        '# 导出时间：${formatExportTime(_now().millisecondsSinceEpoch)}',
        '# 记录 ${list.length} 条（含墓碑 '
            '${list.where((b) => b.deleted).length} 条）',
        '# 恢复方式：把 data.json 与 thumbs/ 放回应用数据目录后重启。',
        '#',
        dataLine,
        '#',
        '文件名\t类型\t状态\t字节数',
      ];
      var thumbsCopied = 0;
      var thumbsMissing = 0;
      for (final b in list) {
        if (b.thumb.isNotEmpty) {
          final src = dirs.thumbFile(b.thumb);
          var status = '缺失';
          var bytes = '';
          try {
            if (await src.exists()) {
              final size = await src.length();
              await thumbDir.create(recursive: true);
              await src.copy(p.join(thumbDir.path, b.thumb));
              status = '已复制';
              bytes = '$size';
              thumbsCopied++;
            } else {
              thumbsMissing++;
            }
          } catch (e) {
            status = '复制失败（$e）';
            thumbsMissing++;
          }
          manifest.add('thumbs/${b.thumb}\t缩略图\t$status\t$bytes');
        }
        if (b.photo.isNotEmpty) {
          // 原图副本只登记、不复制（见方法注释）
          final mf = dirs.mediaFile(b.photo);
          var status = '缺失';
          var bytes = '';
          try {
            if (await mf.exists()) {
              status = '本机有（未复制）';
              bytes = '${await mf.length()}';
            }
          } catch (_) {}
          manifest.add('media/${b.photo}\t原图副本\t$status\t$bytes');
        }
      }
      manifest.insert(
        3,
        '# 缩略图：已复制 $thumbsCopied 个'
        '${thumbsMissing > 0 ? '，缺失 $thumbsMissing 个（重新扫描可重建）' : ''}',
      );
      await File(p.join(dir.path, 'files.txt')).writeAsString(
        '${manifest.join('\r\n')}\r\n',
        flush: true,
      );

      return ExportResult(
        ok: true,
        path: dir.path,
        message: '已备份到：${dir.path}（data.json + $thumbsCopied 个缩略图）',
      );
    } catch (e) {
      return ExportResult.failure('导出备份失败：$e');
    }
  }

  String _stamp() {
    final d = _now();
    String two(int v) => v < 10 ? '0$v' : '$v';
    return '${d.year}${two(d.month)}${two(d.day)}-'
        '${two(d.hour)}${two(d.minute)}${two(d.second)}';
  }

  /// 同一秒连点两次导出时别互相覆盖。
  Future<File> _uniqueFile(Directory dir, String name) async {
    final stem = p.basenameWithoutExtension(name);
    final ext = p.extension(name);
    var candidate = File(p.join(dir.path, name));
    var i = 2;
    while (await candidate.exists()) {
      candidate = File(p.join(dir.path, '$stem-$i$ext'));
      i++;
    }
    return candidate;
  }

  Future<Directory> _uniqueDir(Directory parent, String name) async {
    var candidate = Directory(p.join(parent.path, name));
    var i = 2;
    while (await candidate.exists()) {
      candidate = Directory(p.join(parent.path, '$name-$i'));
      i++;
    }
    return candidate;
  }
}
