import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:wxbills/src/app/app_controller.dart';
import 'package:wxbills/src/data/app_dirs.dart';
import 'package:wxbills/src/data/store.dart';
import 'package:wxbills/src/model/bill.dart';
import 'package:wxbills/src/model/ledger_stats.dart';
import 'package:wxbills/src/platform/photo_source.dart';

import 'support/temp_cleanup.dart';

/// 不碰平台通道、不读图的图片源。
class SilentSource implements PhotoSource {
  @override
  bool get supportsRefreshDate => false;
  @override
  bool get supportsCopyImage => false;
  @override
  Future<bool> copyImage(String path) async => false;
  @override
  String get listError => '';
  @override
  String get loadError => '';
  @override
  Future<({String path, String name})?> pickFolder() async => null;
  @override
  Future<bool> folderExists(String folderPath) async => true;
  @override
  Future<List<PhotoRef>> listImages(
    String folderPath, {
    String folderId = '',
  }) async => const [];
  @override
  Future<OcrImage?> loadForOcr(String path, {int maxDim = 1600}) async => null;
  @override
  Future<Uint8List?> makeThumbBytes(String path, {int maxDim = 256}) async =>
      null;
  @override
  Future<RefreshOutcome> refreshDate(String path, String? folderPath) async =>
      const RefreshOutcome(ok: false);
  @override
  Future<int?> originalLength(String path) async => null;
  @override
  Future<Uint8List?> readOriginal(String path) async => null;
}

/// 可控扫描源：指定相册里的图片，并能在识别某一张时回调一次。
/// 用来模拟「扫描进行中用户点了停止」（B2）。
class ScanSource extends SilentSource {
  ScanSource(this.images);

  final List<String> images;
  void Function()? onLoad;

  @override
  Future<List<PhotoRef>> listImages(
    String folderPath, {
    String folderId = '',
  }) async => [
    for (final path in images)
      PhotoRef(
        path: path,
        name: path.split('/').last,
        modified: 1700000000000,
        size: 10,
        folderId: folderId,
      ),
  ];

  @override
  Future<OcrImage?> loadForOcr(String path, {int maxDim = 1600}) async {
    final cb = onLoad;
    onLoad = null;
    cb?.call();
    return null;
  }
}

Bill bill(
  String id, {
  int? cents = 1050,
  String note = '',
  int fileModified = 1700000000000,
  int updatedAt = 1700000000000,
  bool manual = false,
  bool deleted = false,
  String folder = '',
}) => Bill(
  id: id,
  name: '$id.png',
  path: '/album/$id.png',
  amountCents: cents,
  confidence: manual ? 1 : 0.9,
  manual: manual,
  fileModified: fileModified,
  importedAt: fileModified,
  updatedAt: updatedAt,
  note: note,
  folder: folder,
  deleted: deleted,
);

Future<(Directory, BillStore, AppController)> setup({
  List<Bill> bills = const [],
  bool addFolder = false,
  PhotoSource? source,
}) async {
  final tmp = await Directory.systemTemp.createTemp('wxbills_feat');
  final dirs = AppDirs(Directory('${tmp.path}/data'));
  await dirs.ensure();
  final store = BillStore(dirs);
  await store.load();
  if (addFolder) store.addFolder('/album', '相册A');
  for (final b in bills) {
    store.put(b);
  }
  await store.save();
  final c = AppController(
    dirs: dirs,
    store: store,
    source: source ?? SilentSource(),
  );
  await c.init();
  return (tmp, store, c);
}

Future<void> clean(Directory tmp) async {
  await Future<void>.delayed(const Duration(milliseconds: 60));
  try {
    await deleteTempDirectory(tmp);
  } catch (_) {}
}

void main() {
  group('A6 手误撤销', () {
    test('改金额后可撤销：金额/manual/备注复原，updatedAt 前移', () async {
      final (tmp, store, c) = await setup(
        bills: [bill('a', cents: 1050, note: '原备注')],
      );
      final before = store.byId('a')!;

      c.setAmount('a', 8880, note: '新备注');
      expect(store.byId('a')!.amountCents, 8880);
      expect(store.byId('a')!.manual, isTrue);
      expect(c.toastActionLabel, '撤销', reason: '保存后 toast 必须带撤销入口');
      expect(c.canUndo, isTrue);

      c.undoLast();
      final after = store.byId('a')!;
      expect(after.amountCents, 1050);
      expect(after.note, '原备注');
      expect(after.manual, before.manual, reason: '撤销不能把「自动识别」留成「手动」');
      expect(after.confidence, before.confidence);
      expect(
        after.updatedAt,
        greaterThan(before.updatedAt),
        reason: '撤销必须 bump updatedAt，否则同步会被另一台设备的旧值赢回来',
      );
      expect(c.canUndo, isFalse);
      expect(c.toast, contains('已撤销'));

      await clean(tmp);
    });

    test('撤销删除：墓碑记录恢复且标为非删除', () async {
      final (tmp, store, c) = await setup(bills: [bill('a')]);

      c.removeBill('a');
      expect(store.bills, isEmpty);
      expect(store.byId('a')!.deleted, isTrue);
      expect(c.toast, contains('已删除'));

      c.undoLast();
      expect(store.byId('a')!.deleted, isFalse);
      expect(store.bills.length, 1);
      expect(c.toast, contains('已恢复'));

      await clean(tmp);
    });

    test('没有可撤销的操作时给出说明，不静默失败', () async {
      final (tmp, _, c) = await setup(bills: [bill('a')]);
      c.undoLast();
      expect(c.toast, '没有可撤销的操作');
      await clean(tmp);
    });

    test('改写备注也能撤销', () async {
      final (tmp, store, c) = await setup(bills: [bill('a', note: '旧')]);
      c.setNote('a', '新');
      expect(store.byId('a')!.note, '新');
      c.undoLast();
      expect(store.byId('a')!.note, '旧');
      await clean(tmp);
    });
  });

  group('A3 月度/区间统计', () {
    test('区间同时筛选列表与合计，且缓存随区间失效', () async {
      final now = DateTime.now();
      final thisMonth = DateTime(now.year, now.month, 5, 12);
      final lastMonth = DateTime(now.year, now.month - 1, 5, 12);
      final (tmp, _, c) = await setup(
        bills: [
          bill('a', cents: 1000, fileModified: thisMonth.millisecondsSinceEpoch),
          bill('b', cents: 2500, fileModified: lastMonth.millisecondsSinceEpoch),
        ],
      );

      expect(c.visibleBills.length, 2, reason: '默认「全部」保持原行为');
      expect(c.visibleSumCents, 3500);

      c.setRange(LedgerRange.current(now));
      // 这一条同时守住「区间进了 _visibleCache 失效键」：漏加就会继续拿到 2 条
      expect(c.visibleBills.length, 1, reason: '切到本月后列表必须立刻只剩本月');
      expect(c.visibleBills.single.id, 'a');
      expect(c.visibleSumCents, 1000);
      expect(c.rangeStats.count, 1);
      expect(c.rangeStats.sumCents, 1000);

      c.setRange(const LedgerRange.all());
      expect(c.visibleBills.length, 2);

      await clean(tmp);
    });

    test('stepRange 从「全部」先跳到本月，再按月翻页', () async {
      final now = DateTime.now();
      final (tmp, _, c) = await setup();
      expect(c.range.isAll, isTrue);

      c.stepRange(1);
      expect(c.range, LedgerRange.current(now));

      c.stepRange(-1);
      final prev = LedgerRange.current(now).step(-1);
      expect(c.range, prev);

      c.stepRange(1);
      expect(c.range, LedgerRange.current(now));

      c.showAllRange();
      expect(c.range.isAll, isTrue);

      await clean(tmp);
    });

    test('区间统计不受搜索框影响（回答的是「这个月收了多少」）', () async {
      final now = DateTime.now();
      final (tmp, _, c) = await setup(
        bills: [
          bill('a', cents: 1000,
              fileModified: DateTime(now.year, now.month, 3).millisecondsSinceEpoch),
          bill('b', cents: 2500,
              fileModified: DateTime(now.year, now.month, 4).millisecondsSinceEpoch),
        ],
      );
      c.setRange(LedgerRange.current(now));
      c.setQuery('不存在的东西');
      expect(c.visibleBills, isEmpty);
      expect(c.rangeStats.count, 2, reason: '统计不能被搜索框带偏');
      expect(c.rangeStats.sumCents, 3500);

      await clean(tmp);
    });
  });

  group('B2 扫描摘要生命周期', () {
    test('新一轮开始清空旧摘要；中途取消不写半截结果、不刷新扫描时间、提示已停止', () async {
      final src = ScanSource([
        '/album/a.png',
        '/album/b.png',
        '/album/c.png',
      ]);
      final (tmp, store, c) = await setup(addFolder: true, source: src);

      // 第一轮正常跑完：摘要里有 3 张
      await c.scan(force: false);
      expect(c.lastScan.hasResult, isTrue, reason: '正常完成应留下摘要');
      expect(c.lastScan.updated, 3);
      expect(c.lastScanAt, greaterThan(0));

      // 造一个已知的旧扫描时间，用来判断取消的一轮有没有把它刷新
      store.touchFolder(store.folders.first.id, 12345);

      var clearedDuringScan = false;
      src.onLoad = () {
        // 已经在扫描中（还没结束）：工具栏不能还挂着上一轮的摘要
        clearedDuringScan = !c.lastScan.hasResult;
        c.cancelBusy();
      };
      await c.scan(force: true);

      expect(clearedDuringScan, isTrue, reason: '开始新一轮时就要清空上一轮摘要');
      expect(
        c.lastScan.hasResult,
        isFalse,
        reason: '中途取消返回的是半截进度，不能写成「最近一次扫描」',
      );
      expect(c.lastScan.updated, 0);
      expect(
        c.lastScanAt,
        12345,
        reason: '被取消的一轮不完整，不能把「上次扫描」时间刷成现在',
      );
      expect(c.toast, contains('已停止'));
      expect(c.busy, isFalse);

      await clean(tmp);
    });
  });

  group('B6 备注候选', () {
    test('当前备注排第一，其余按最近修改倒序、去重、限条数', () async {
      final (tmp, _, c) = await setup(
        bills: [
          bill('a', note: '当前', updatedAt: 100),
          bill('b', note: '客户B', updatedAt: 300),
          bill('c', note: '客户C', updatedAt: 200),
          bill('d', note: '客户B', updatedAt: 100), // 重复
          bill('e', note: '  ', updatedAt: 400), // 空白忽略
        ],
      );
      final suggestions = c.noteSuggestions(c.store.byId('a')!);
      expect(suggestions.first, '当前');
      expect(suggestions, containsAllInOrder(['当前', '客户B', '客户C']));
      expect(suggestions.where((s) => s == '客户B').length, 1);

      final limited = c.noteSuggestions(c.store.byId('a')!, limit: 2);
      expect(limited.length, 2);

      await clean(tmp);
    });

    test('已删除（墓碑）记录的备注不会再出现在候选里', () async {
      final (tmp, store, c) = await setup(
        bills: [
          bill('a', note: '在用的备注'),
          bill('b', note: '已删除客户的备注'),
        ],
      );
      store.remove('b');

      final suggestions = c.noteSuggestions(store.byId('a')!);
      expect(suggestions, contains('在用的备注'));
      expect(
        suggestions,
        isNot(contains('已删除客户的备注')),
        reason: '墓碑上的备注已经没用了，不该在编辑时被推荐',
      );

      await clean(tmp);
    });
  });

  group('A2 导出（控制器层）', () {
    test('只读模式拒绝导出，绝不动 data.json', () async {
      final tmp = await Directory.systemTemp.createTemp('wxbills_ro_export');
      final dirs = AppDirs(Directory('${tmp.path}/data'));
      await dirs.ensure();
      await dirs.dataFile.writeAsString('{not json');
      final before = await dirs.dataFile.readAsString();
      final store = BillStore(dirs);
      await store.load();
      final c = AppController(dirs: dirs, store: store, source: SilentSource());
      await c.init();
      expect(c.readOnly, isTrue);

      final r1 = await c.exportCsv();
      final r2 = await c.exportBackup();
      expect(r1.ok, isFalse);
      expect(r2.ok, isFalse);
      expect(r1.message, contains('只读模式'));
      expect(await dirs.dataFile.readAsString(), before);

      await clean(tmp);
    });

    test('正常导出 CSV 返回可展示的完整路径', () async {
      final (tmp, _, c) = await setup(bills: [bill('a', cents: 2450)]);
      final r = await c.exportCsv();
      expect(r.ok, isTrue);
      expect(File(r.path).existsSync(), isTrue);
      expect(r.message, contains(r.path));
      await clean(tmp);
    });

    test('备份导出前先 flush 待写数据：data.json 不会比内存账本落后一笔', () async {
      final (tmp, store, c) = await setup(bills: [bill('a', cents: 1000)]);
      // 模拟界面里的保存还没落盘（_persist 是 fire-and-forget）：
      // 只改内存账本，不 await save。
      store.put(bill('b', cents: 2450));

      final r = await c.exportBackup();
      expect(r.ok, isTrue, reason: r.message);
      final backupJson =
          await File(p.join(r.path, 'data.json')).readAsString();
      expect(
        backupJson,
        contains('"id":"b"'),
        reason: '导出前要 await save() 把在途写入刷完，否则备份比账本少最后一笔',
      );

      await clean(tmp);
    });
  });
}
