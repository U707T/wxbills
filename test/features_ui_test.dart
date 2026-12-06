import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wxbills/src/app/app.dart';
import 'package:wxbills/src/app/app_controller.dart';
import 'package:wxbills/src/data/app_dirs.dart';
import 'package:wxbills/src/data/store.dart';
import 'package:wxbills/src/model/bill.dart';
import 'package:wxbills/src/model/ledger_stats.dart';
import 'package:wxbills/src/platform/photo_source.dart';
import 'package:wxbills/src/platform/window_shell.dart';

/// 可配置「相册里有哪些图」的替身（不碰平台通道）。
class FakeSource implements PhotoSource {
  FakeSource({this.images = const []});

  final List<String> images;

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

final Map<String, AppController> _controllers = {};

Future<(Directory, AppController)> build(
  WidgetTester tester, {
  List<Bill> bills = const [],
  bool addFolder = false,
  FakeSource? source,
}) async {
  late Directory tmp;
  late AppController controller;
  await tester.runAsync(() async {
    tmp = await Directory.systemTemp.createTemp('wxbills_feat_ui');
    final dirs = AppDirs(Directory('${tmp.path}/data'));
    await dirs.ensure();
    final store = BillStore(dirs);
    await store.load();
    if (addFolder) store.addFolder('/album', '相册A');
    for (final b in bills) {
      store.put(b);
    }
    await store.save();
    controller = AppController(
      dirs: dirs,
      store: store,
      source: source ?? FakeSource(),
    );
    await controller.init();
  });
  _controllers[tmp.path] = controller;
  return (tmp, controller);
}

Future<void> cleanup(WidgetTester tester, Directory tmp) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  _controllers.remove(tmp.path)?.dispose();
  await tester.runAsync(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    }
  });
}

Bill sample(
  String id,
  int cents, {
  String note = '',
  int fileModified = 1700000000000,
  bool manual = false,
}) => Bill(
  id: id,
  name: '$id.png',
  path: '/album/$id.png',
  amountCents: cents,
  confidence: manual ? 1 : 0.9,
  manual: manual,
  fileModified: fileModified,
  importedAt: fileModified,
  updatedAt: fileModified,
  note: note,
);

void main() {
  tearDown(WindowShell.resetForTest);

  // ------------------------------------------------------------ B3 来源文件夹
  testWidgets('B3 列表行显示来源文件夹名，窄模式只留时间', (tester) async {
    final (tmp, controller) = await build(
      tester,
      bills: [sample('a', 1050)],
      addFolder: true,
    );
    await tester.pumpWidget(WxBillsApp(controller: controller));
    await tester.pumpAndSettle();
    expect(find.textContaining('相册A · '), findsOneWidget);

    // 窄模式（360px）必须降级：只保留时间，否则整行被挤成省略号
    WindowShell.debugSupportedOverride = true;
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(360, 720);
    addTearDown(tester.view.reset);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('相册A · '), findsNothing);

    await cleanup(tester, tmp);
  });

  // ------------------------------------------------------------ B4 文字查询说明
  testWidgets('B4 文字查询无命中：列表清空并说明查的是什么', (tester) async {
    final (tmp, controller) = await build(tester, bills: [sample('a', 1050)]);
    await tester.pumpWidget(WxBillsApp(controller: controller));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '客户不存在');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    expect(find.text('¥ 10.50'), findsNothing, reason: '文字查询没命中就该空列表');
    expect(
      find.textContaining('没有名称或备注包含「客户不存在」的记录'),
      findsWidgets,
      reason: '必须说清查的是什么，否则空列表会被当成记录丢失',
    );

    await cleanup(tester, tmp);
  });

  // ------------------------------------------------------------ B6 备注候选
  testWidgets('B6 编辑框给出最近用过的备注，点一下填入并保存', (tester) async {
    final (tmp, controller) = await build(
      tester,
      bills: [
        sample('a', 1050, note: '客户A'),
        sample('b', 2450, note: '客户B'),
      ],
    );
    await tester.pumpWidget(WxBillsApp(controller: controller));
    await tester.pumpAndSettle();

    await tester.tap(find.text('¥ 10.50'));
    await tester.pumpAndSettle();
    expect(find.text('最近用过的备注（点一下填入）'), findsOneWidget);

    // 当前记录自带的备注也在候选里（排第一），但写的是别的备注
    await tester.tap(find.widgetWithText(ActionChip, '客户B'));
    await tester.pumpAndSettle();
    final noteField = tester.widget<TextField>(find.byType(TextField).at(2));
    expect(noteField.controller!.text, '客户B', reason: '点候选应直接填入');

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(controller.store.byId('a')!.note, '客户B');

    await cleanup(tester, tmp);
  });

  // ------------------------------------------------------------ A6 手误撤销
  testWidgets('A6 保存后 toast 带「撤销」，点了恢复原金额', (tester) async {
    final (tmp, controller) = await build(
      tester,
      bills: [sample('a', 1050)],
    );
    await tester.pumpWidget(WxBillsApp(controller: controller));
    await tester.pumpAndSettle();

    await tester.tap(find.text('¥ 10.50'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(1), '88.8');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(controller.store.byId('a')!.amountCents, 8880);
    expect(find.text('撤销'), findsOneWidget, reason: '误改必须能当场撤销');

    await tester.tap(find.text('撤销'));
    await tester.pump();
    expect(controller.store.byId('a')!.amountCents, 1050);
    expect(controller.store.byId('a')!.manual, isFalse, reason: '撤销后回到自动识别');
    expect(find.text('¥ 10.50'), findsOneWidget);

    await tester.pump(const Duration(seconds: 6)); // 让 SnackBar 定时器走完
    await cleanup(tester, tmp);
  });

  // ------------------------------------------------------------ B1 同步失败说明卡
  testWidgets('B1 上次同步失败时点同步先弹说明卡（原因 + 去设置 + 重试）', (tester) async {
    final (tmp, controller) = await build(tester);
    controller.updateSync(
      const SyncConfig(
        url: 'https://dav.example.com/dav',
        username: 'u',
        password: 'p',
        autoSync: false,
        lastSyncOk: false,
        lastSyncMessage: '同步失败：账号或密码不对。坚果云要使用「应用密码」。',
      ),
    );
    await tester.pumpWidget(WxBillsApp(controller: controller));
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.cloud_off_rounded), findsOneWidget);
    await tester.tap(find.byIcon(Icons.cloud_off_rounded));
    await tester.pumpAndSettle();

    expect(find.text('上次同步失败'), findsOneWidget);
    expect(find.textContaining('应用密码'), findsOneWidget);
    expect(find.text('去设置检查'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    // 「去设置检查」要真的能到设置页
    await tester.tap(find.text('去设置检查'));
    await tester.pumpAndSettle();
    expect(find.text('WebDAV 同步'), findsOneWidget);

    await cleanup(tester, tmp);
  });

  // ------------------------------------------------------------ B2 扫描结果留存
  testWidgets('B2 扫描后工具栏长期显示更新/未识别，点开有完整摘要', (tester) async {
    final (tmp, controller) = await build(
      tester,
      addFolder: true,
      source: FakeSource(images: ['/album/a.png', '/album/b.png']),
    );
    await tester.runAsync(() => controller.scan(force: false));
    await tester.pumpWidget(WxBillsApp(controller: controller));
    await tester.pumpAndSettle();

    expect(controller.lastScan.updated, 2);
    expect(find.textContaining('更新 2 张'), findsOneWidget);
    expect(
      find.text('上次扫描 刚刚 · 更新 2 张 · 2 张未识别'),
      findsOneWidget,
      reason: '扫描结果要长期留在主界面，不能只靠 3 秒 toast',
    );

    await tester.tap(find.textContaining('更新 2 张'));
    await tester.pumpAndSettle();
    expect(find.text('最近一次扫描'), findsOneWidget);
    expect(find.textContaining('2 张图片读取失败'), findsOneWidget);

    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await cleanup(tester, tmp);
  });

  // ------------------------------------------------------------ A3 月度/区间统计
  testWidgets('A3 区间条：标题合计跟随区间，区间条不再重复同一份合计', (tester) async {
    final now = DateTime.now();
    final (tmp, controller) = await build(
      tester,
      bills: [
        sample('a', 3100,
            fileModified: DateTime(now.year, now.month, 3, 12).millisecondsSinceEpoch),
        sample('b', 1050,
            fileModified: DateTime(2023, 11, 15, 12).millisecondsSinceEpoch),
      ],
    );
    await tester.pumpWidget(WxBillsApp(controller: controller));
    await tester.pumpAndSettle();

    // 默认「全部」：标题栏是整本账口径，区间条只标示/切换区间，不再写第二份合计
    expect(find.textContaining('共 2 张 · 合计 ¥41.50'), findsOneWidget);
    expect(find.text('全部'), findsOneWidget);
    expect(find.textContaining('笔 ·'), findsNothing, reason: '同屏合计只能有一份（A3）');
    expect(find.text('¥ 10.50'), findsOneWidget);

    // 下一月：从「全部」先跳到本月
    await tester.tap(find.byIcon(Icons.chevron_right));
    await tester.pumpAndSettle();
    expect(controller.range, LedgerRange.current(now));
    expect(find.text('¥ 10.50'), findsNothing, reason: '上个月的记录不该出现在本月视图');
    expect(find.text('¥ 31'), findsOneWidget);
    expect(
      find.textContaining('${now.year}年${now.month}月 · 共 1 张 · 合计 ¥31'),
      findsOneWidget,
      reason: '标题合计必须跟随当前区间，不能还是整本账的口径',
    );
    expect(
      find.text('${now.year}年${now.month}月'),
      findsOneWidget,
      reason: '区间条必须标出当前看的是哪个月',
    );
    expect(find.textContaining('笔 ·'), findsNothing, reason: '同屏合计只能有一份（A3）');

    // 回到全部
    await tester.tap(find.widgetWithText(TextButton, '全部'));
    await tester.pumpAndSettle();
    expect(controller.range.isAll, isTrue);
    expect(find.text('¥ 10.50'), findsOneWidget);
    expect(find.textContaining('共 2 张 · 合计 ¥41.50'), findsOneWidget);

    await cleanup(tester, tmp);
  });

  // ------------------------------------------------------------ A2 设置页导出入口
  testWidgets('A2 设置页有数据导出卡片，导出 CSV 后显示路径', (tester) async {
    final (tmp, controller) = await build(
      tester,
      bills: [sample('a', 2450)],
    );
    await tester.pumpWidget(WxBillsApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('数据导出'),
      240,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('导出 CSV'), findsOneWidget);
    expect(find.text('账本备份'), findsOneWidget);

    await tester.ensureVisible(find.text('导出 CSV'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('导出 CSV'));
    // 导出是真实文件 IO（且内部有多次 await）：testWidgets 的 fake async 里
    // 必须交替 runAsync + pump，才能让每一段 IO 完成并把 setState 推到界面上。
    // 不能用 pumpAndSettle：导出中的 busy 转圈是无限动画，永远 settle 不了。
    for (var i = 0; i < 80; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 20));
      if (find.textContaining('export').evaluate().isNotEmpty) break;
    }
    expect(find.textContaining('export'), findsOneWidget, reason: '导出后要能看到路径');

    await cleanup(tester, tmp);
  });
}
