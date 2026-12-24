import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:wxbills/src/data/app_dirs.dart';
import 'package:wxbills/src/data/scanner.dart';
import 'package:wxbills/src/data/store.dart';
import 'package:wxbills/src/model/bill.dart';
import 'package:wxbills/src/platform/photo_source.dart';

import 'support/temp_cleanup.dart';

/// 假图片源：用真实文件系统模拟一个相册目录，但读图/缩略图走可注入的假实现，
/// 这样测试不依赖任何 Android 能力，也不会去解码真图片。
class FakePhotoSource implements PhotoSource {
  FakePhotoSource(this.root, {this.amounts = const {}});

  final Directory root;

  /// 文件名 → 假 OCR 结果的金额文本（null 表示认不出来）
  final Map<String, String?> amounts;

  bool refreshSupported = true;
  int refreshCalls = 0;
  bool folderAccessible = true;

  /// 刷新时是否模拟「重建文件 → 路径变化」
  bool changePathOnRefresh = false;

  @override
  bool get supportsRefreshDate => refreshSupported;

  @override
  bool get supportsCopyImage => false;
  @override
  String get listError => '';

  @override
  Future<int?> originalLength(String path) async => null;

  @override
  Future<bool> copyImage(String path) async => false;

  /// 同步上传原图用：测试替身不参与原图同步
  @override
  Future<Uint8List?> readOriginal(String path) async => null;

  @override
  String get loadError => '';

  @override
  Future<({String path, String name})?> pickFolder() async =>
      (path: root.path, name: root.path.split(Platform.pathSeparator).last);

  @override
  Future<bool> folderExists(String folderPath) async => folderAccessible;

  @override
  Future<List<PhotoRef>> listImages(
    String folderPath, {
    String folderId = '',
  }) async {
    final out = <PhotoRef>[];
    for (final e in root.listSync(recursive: true)) {
      if (e is! File) continue;
      final name = e.path.split(Platform.pathSeparator).last;
      if (!isImageName(name)) continue;
      final st = e.statSync();
      out.add(
        PhotoRef(
          path: e.path,
          name: name,
          modified: st.modified.millisecondsSinceEpoch,
          size: st.size,
          folderId: folderId,
          isSaf: false,
        ),
      );
    }
    return out;
  }

  @override
  Future<OcrImage?> loadForOcr(String path, {int maxDim = 1600}) async {
    // 用一个 60x80 的纯白图代替：识别器会直接返回空结果，
    // 具体的金额由 _FakeReader 逻辑覆盖（见 readOne / recognize 的注入）
    return OcrImage(
      Uint8List(60 * 80 * 4)..fillRange(0, 60 * 80 * 4, 255),
      60,
      80,
    );
  }

  @override
  Future<Uint8List?> makeThumbBytes(String path, {int maxDim = 256}) async {
    // 内容里带上路径长度，模拟「每张图的缩略图不同」
    return Uint8List.fromList([1, 2, 3, path.length & 0xFF]);
  }

  @override
  Future<RefreshOutcome> refreshDate(String path, String? folderPath) async {
    refreshCalls++;
    if (changePathOnRefresh) {
      return RefreshOutcome(
        ok: true,
        newPath: '${path}_r.png',
        message: '已重建为新图片',
      );
    }
    return const RefreshOutcome(ok: true, message: '已刷新');
  }
}

Future<(Directory, AppDirs, BillStore)> setup() async {
  final root = await Directory.systemTemp.createTemp('wxbills_scan');
  final dirs = AppDirs(Directory('${root.path}_data'));
  await dirs.ensure();
  final store = BillStore(dirs);
  await store.load();
  return (root, dirs, store);
}

void writeImage(Directory dir, String name, {DateTime? modified}) {
  final f = File('${dir.path}/$name');
  final image = img.Image(width: 4, height: 4);
  f.writeAsBytesSync(img.encodePng(image));
  if (modified != null) f.setLastModifiedSync(modified);
}

void main() {
  test('首次扫描：每张图入库、生成缩略图、统计正确', () async {
    final (root, dirs, store) = await setup();
    final album = Directory('${root.path}/album')..createSync();
    writeImage(album, 'a.png');
    writeImage(album, 'b.png');
    File('${album.path}/note.txt').writeAsStringSync('不是图片');

    final source = FakePhotoSource(album);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(album.path, 'album');

    final r = await scanner.scanAll();
    expect(r.total, 2);
    expect(store.count, 2);
    expect(
      store.bills.every((b) => b.thumb.isNotEmpty),
      isTrue,
      reason: '缩略图应生成，否则另一台设备看不到图',
    );
    for (final b in store.bills) {
      expect(File('${dirs.thumbDir.path}/${b.thumb}').existsSync(), isTrue);
    }

    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  test('增量扫描：没改动的图不会重复处理（第二次秒回）', () async {
    final (root, dirs, store) = await setup();
    final album = Directory('${root.path}/album')..createSync();
    writeImage(album, 'a.png');
    writeImage(album, 'b.png');

    final source = FakePhotoSource(album);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(album.path, 'album');

    await scanner.scanAll();
    final before = store.bills.map((b) => '${b.id}:${b.updatedAt}').toList();

    final r2 = await scanner.scanAll();
    expect(r2.updated, 0, reason: '文件没变就不该有更新');
    expect(
      store.bills.map((b) => '${b.id}:${b.updatedAt}').toList(),
      before,
      reason: 'id 与 updatedAt 都不应变（否则会误触发同步）',
    );

    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  test('手工确认过的金额：重新扫描（含强制重识别）也不会被覆盖', () async {
    final (root, dirs, store) = await setup();
    final album = Directory('${root.path}/album')..createSync();
    writeImage(album, 'a.png');

    final source = FakePhotoSource(album);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(album.path, 'album');
    await scanner.scanAll();

    final id = store.bills.first.id;
    store.setAmount(id, 2450, note: '客户确认');
    await store.save();

    // 强制重识别（相当于「重新识别全部」）
    await scanner.scanAll(forceRecheck: true);

    final after = store.byId(id)!;
    expect(after.amountCents, 2450, reason: '手工金额被自动结果冲掉了');
    expect(after.note, '客户确认', reason: '备注被冲掉了');
    expect(after.manual, isTrue);

    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  test('文件被删除 → 记录软删除（墓碑），不是直接消失', () async {
    final (root, dirs, store) = await setup();
    final album = Directory('${root.path}/album')..createSync();
    writeImage(album, 'a.png');
    writeImage(album, 'b.png');

    final source = FakePhotoSource(album);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(album.path, 'album');
    await scanner.scanAll();
    expect(store.count, 2);

    File('${album.path}/a.png').deleteSync();
    await scanner.scanAll();

    expect(store.count, 1);
    expect(
      store.allIncludingDeleted.where((b) => b.deleted).length,
      1,
      reason: '删除要留墓碑才能同步给别的设备',
    );

    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  test('目录不可访问时不会误删记录（拔 U 盘 / 撤授权）', () async {
    final (root, dirs, store) = await setup();
    final album = Directory('${root.path}/album')..createSync();
    writeImage(album, 'a.png');

    final source = FakePhotoSource(album);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(album.path, 'album');
    await scanner.scanAll();
    expect(store.count, 1);

    // 模拟授权被撤销：列不出图，且目录不可访问
    source.folderAccessible = false;
    album.deleteSync(recursive: true);
    await scanner.scanAll();

    expect(store.count, 1, reason: '目录不可访问时不能把记录删掉');

    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  test('从别的设备同步来的记录（本机没有该文件）不会被扫描误删', () async {
    final (root, dirs, store) = await setup();
    final album = Directory('${root.path}/album')..createSync();
    writeImage(album, 'mine.png');

    final source = FakePhotoSource(album);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(album.path, 'album');
    await scanner.scanAll();
    expect(store.count, 1);

    // 模拟从另一台设备同步过来的记录：路径属于那台设备，本机不存在这个文件
    store.put(
      const Bill(
        id: 'remote-1',
        name: 'phone.png',
        path: '/storage/emulated/0/DCIM/phone.png',
        amountCents: 999,
        confidence: 0.9,
        manual: false,
        fileModified: 1,
        importedAt: 1,
        updatedAt: 1,
        folder: 'other-device-folder-id',
      ),
    );
    await store.save();

    await scanner.scanAll();

    expect(
      store.byId('remote-1')!.deleted,
      isFalse,
      reason: '本机没有这个文件 ≠ 它被删除了，不能打墓碑（否则会同步回去抹掉别的设备的数据）',
    );
    expect(store.count, 2);

    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  test('没有导入目录时给出可读提示，不抛异常', () async {
    final (root, dirs, store) = await setup();
    final source = FakePhotoSource(Directory(root.path));
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    final r = await scanner.scanAll();
    expect(r.finished, isTrue);
    expect(r.message, contains('还没有导入'));
    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  test('多目录里同一张图只入库一次', () async {
    final (root, dirs, store) = await setup();
    final a = Directory('${root.path}/a')..createSync();
    writeImage(a, 'same.png');

    final source = FakePhotoSource(a);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(a.path, 'a');
    store.addFolder(a.path, 'a2');
    final r = await scanner.scanAll();
    expect(r.total, 1, reason: '同一路径应去重');
    expect(store.count, 1);

    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  test('两个目录里各有一份同一张图：合并成一条，不留两条记录翻倍', () async {
    final (root, dirs, store) = await setup();
    // 相册 + 它的备份目录：同一个文件的两份副本，名字与字节数都一样
    final album = Directory('${root.path}/album')..createSync();
    final backup = Directory('${root.path}/backup')..createSync();
    writeImage(album, 'same.png', modified: DateTime(2026, 3, 4, 5, 6, 7));
    File('${album.path}/same.png').copySync('${backup.path}/same.png');

    final source = FakePhotoSource(root);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(album.path, 'album');
    store.addFolder(backup.path, 'backup');
    await scanner.scanAll();
    expect(store.count, 2, reason: '两个路径先各自建一条记录（这一步是现状，不是缺陷）');

    // 两条都识别出同一个金额（真实场景里同一张图必然识别成同一个数）
    for (final b in store.bills) {
      store.setAmount(b.id, 6650);
    }
    await store.save();

    final r = await scanner.scanAll();

    expect(store.count, 1, reason: '同图两条记录必须收敛成一条（否则列表两行、合计翻倍）');
    expect(store.allIncludingDeleted.length, 2, reason: '另一条留墓碑，不能凭空消失');
    final survivor = store.bills.single;
    expect(survivor.amountCents, 6650);
    expect(survivor.path, endsWith('same.png'));
    expect(r.message, contains('已合并'));

    // 幂等：再扫一次不该再合并、也不该给被打掉的那份副本重建记录
    final r2 = await scanner.scanAll();
    expect(store.count, 1);
    expect(r2.message, isNot(contains('已合并')));

    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  // ---------------------------------------------------------------- 改名 / 移动

  test('图片改名：按文件指纹把旧记录接回新路径，手工金额/备注不丢、不打墓碑', () async {
    final (root, dirs, store) = await setup();
    final album = Directory('${root.path}/album')..createSync();
    writeImage(album, 'a.png', modified: DateTime(2026, 1, 2, 3, 4, 5));

    final source = FakePhotoSource(album);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(album.path, 'album');
    await scanner.scanAll();
    final id = store.bills.single.id;

    store.setAmount(id, 2450, note: '张三 已付');
    await store.save();
    final updatedAt = store.byId(id)!.updatedAt;

    // 改名（资源管理器 F2 / 相册改名：mtime 与字节数都不变）
    File('${album.path}/a.png').renameSync('${album.path}/改名后.png');

    final r = await scanner.scanAll();

    expect(store.count, 1, reason: '改名后仍应是同一条记录，不能变成「墓碑 + 新建」');
    final b = store.byId(id);
    expect(b, isNotNull, reason: 'id 是跨设备主键，不能换');
    expect(b!.path, endsWith('改名后.png'));
    expect(b.name, '改名后.png');
    expect(b.deleted, isFalse, reason: '旧记录一旦成墓碑，会按删除优先同步删掉另一台设备的同一条');
    expect(b.amountCents, 2450, reason: '手工金额不能丢');
    expect(b.note, '张三 已付', reason: '手写备注不能丢（不可恢复的用户数据）');
    expect(b.manual, isTrue);
    expect(
      b.updatedAt,
      updatedAt,
      reason: 'path 是设备私有字段，改它不该刷新 LWW 时间（否则会压过另一台设备的修改）',
    );
    expect(store.allIncludingDeleted.where((x) => x.deleted), isEmpty);
    expect(r.message, contains('重新关联'));

    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  test('图片移动到子目录：同一条记录跟着走', () async {
    final (root, dirs, store) = await setup();
    final album = Directory('${root.path}/album')..createSync();
    writeImage(album, 'a.png', modified: DateTime(2026, 1, 2, 3, 4, 5));

    final source = FakePhotoSource(album);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(album.path, 'album');
    await scanner.scanAll();
    final id = store.bills.single.id;
    store.setAmount(id, 8800, note: '移到相册子目录');
    await store.save();

    final sub = Directory('${album.path}/sub')..createSync();
    File('${album.path}/a.png').renameSync('${sub.path}/a.png');

    await scanner.scanAll();

    expect(store.count, 1);
    final b = store.byId(id)!;
    expect(b.path.replaceAll('\\', '/'), endsWith('sub/a.png'));
    expect(b.amountCents, 8800);
    expect(b.note, '移到相册子目录');
    expect(store.allIncludingDeleted.where((x) => x.deleted), isEmpty);

    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  test('换了一张同名图但指纹对不上：不会误关联，仍按删除 + 新建处理', () async {
    final (root, dirs, store) = await setup();
    final album = Directory('${root.path}/album')..createSync();
    writeImage(album, 'a.png', modified: DateTime(2026, 1, 2, 3, 4, 5));

    final source = FakePhotoSource(album);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(album.path, 'album');
    await scanner.scanAll();
    final oldId = store.bills.single.id;
    store.setAmount(oldId, 2450, note: '旧图的备注');
    await store.save();

    // 旧图被删掉，同一个目录里出现另一张图：即使大小/时间被改成一样，文件名也不同——
    // 不是同一个文件，不能把手工金额接过去。
    File('${album.path}/a.png').deleteSync();
    final replaced = File('${album.path}/b.png')
      ..writeAsBytesSync(List<int>.filled(2000, 7));
    replaced.setLastModifiedSync(DateTime(2026, 2, 3, 4, 5, 6));

    await scanner.scanAll();

    expect(store.count, 1, reason: '旧记录墓碑 + 新记录');
    expect(store.allIncludingDeleted.length, 2);
    expect(store.byId(oldId)!.deleted, isTrue, reason: '确实是另一个文件，旧记录应留墓碑');
    final fresh = store.bills.single;
    expect(fresh.id, isNot(oldId));
    expect(fresh.amountCents, isNull, reason: '新图不能被接上旧图的金额');

    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  // ---------------------------------------------------------------- 跨设备同图

  test('跨设备同一张图：本机扫描认领远端记录，不新建重复记录', () async {
    final (root, dirs, store) = await setup();
    final album = Directory('${root.path}/album')..createSync();
    final shot = File('${album.path}/shot.png');
    shot.writeAsBytesSync(List<int>.filled(1200, 3));
    shot.setLastModifiedSync(DateTime(2026, 3, 4, 5, 6, 7));

    final source = FakePhotoSource(album);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(album.path, 'album');

    // 另一台设备同步来的记录：本机还没有 path，文件名与字节数跟这张图一样
    store.put(
      const Bill(
        id: 'remote-1',
        name: 'shot.png',
        path: '',
        amountCents: 6650,
        confidence: 0.95,
        manual: false,
        fileModified: 1,
        importedAt: 1,
        updatedAt: 1,
        size: 1200,
      ),
    );
    await store.save();

    final r = await scanner.scanAll();

    expect(store.count, 1, reason: '不能建第二条重复记录（否则列表两条、合计翻倍）');
    expect(store.allIncludingDeleted.length, 1);
    final got = store.byId('remote-1')!;
    expect(got.path, endsWith('shot.png'), reason: '应把本机路径补到远端记录上');
    expect(got.amountCents, 6650, reason: '认领要保留另一台设备已经识别/确认的金额');
    expect(got.deleted, isFalse);
    expect(r.message, contains('认领'));

    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  test('文件名相同但字节数不同：不认领，按新图建记录', () async {
    final (root, dirs, store) = await setup();
    final album = Directory('${root.path}/album')..createSync();
    final shot = File('${album.path}/shot.png');
    shot.writeAsBytesSync(List<int>.filled(1200, 3));
    shot.setLastModifiedSync(DateTime(2026, 3, 4, 5, 6, 7));

    final source = FakePhotoSource(album);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(album.path, 'album');
    store.put(
      const Bill(
        id: 'remote-1',
        name: 'shot.png',
        path: '',
        amountCents: 6650,
        confidence: 0.95,
        manual: false,
        fileModified: 1,
        importedAt: 1,
        updatedAt: 1,
        size: 999,
      ),
    );
    await store.save();

    await scanner.scanAll();

    expect(store.count, 2, reason: '字节数不同就是另一张图，不能认领');
    expect(store.byId('remote-1')!.path, isEmpty);

    await deleteTempDirectory(root);
    await deleteTempDirectory(dirs.root);
  });

  // ------------------------------------------- 跨设备同图：两端各自先扫描（合并）

  /// 造一个「本机已经扫描过这张图」的场景：一条 path 指向真实文件的本机记录。
  ///
  /// 与 [FakePhotoSource.listImages] 用的是同一套元信息（真实文件的大小与 mtime），
  /// 所以这条记录走的是增量扫描的「没变化」分支，不会被重新识别。
  Future<({Directory root, AppDirs dirs, BillStore store, Scanner scanner, String path, int size, int modified})>
  scannedLocally() async {
    final (root, dirs, store) = await setup();
    final album = Directory('${root.path}/album')..createSync();
    final shot = File('${album.path}/shot.png');
    shot.writeAsBytesSync(List<int>.filled(1200, 3));
    shot.setLastModifiedSync(DateTime(2026, 3, 4, 5, 6, 7));
    final source = FakePhotoSource(album);
    final scanner = Scanner(store: store, source: source, dirs: dirs);
    store.addFolder(album.path, 'album');
    // path / size / modified 一律取「列目录返回的那份」——生产代码里的
    // Bill.path 就是这么来的。手拼 `'${dir.path}/shot.png'` 在 Windows 上
    // 分隔符与 dart:io 返回的不一致，会让下面几个合并用例配不上已有记录，
    // 表现成「合并分支根本没走到」的假失败。
    final ref = (await source.listImages(album.path, folderId: '')).single;
    return (
      root: root,
      dirs: dirs,
      store: store,
      scanner: scanner,
      path: ref.path,
      size: ref.size,
      modified: ref.modified,
    );
  }

  test('两端各自先扫描：同一张图合并成一条，不新建也不丢金额', () async {
    final s = await scannedLocally();
    // 本机这条已经识别出金额（并手工确认过），另一台设备也有同图同金额的记录
    s.store.put(
      Bill(
        id: 'local-1',
        name: 'shot.png',
        path: s.path,
        amountCents: 6650,
        confidence: 0.95,
        manual: true,
        fileModified: s.modified,
        importedAt: 2000,
        updatedAt: 2000,
        size: s.size,
      ),
    );
    s.store.put(
      Bill(
        id: 'remote-1',
        name: 'shot.png',
        path: '',
        amountCents: 6650,
        confidence: 0.95,
        manual: false,
        fileModified: 1,
        importedAt: 1,
        updatedAt: 1,
        size: s.size,
      ),
    );

    final r = await s.scanner.scanAll();

    expect(s.store.count, 1, reason: '同图两条记录必须收敛成一条（否则合计翻倍）');
    expect(s.store.allIncludingDeleted.length, 2, reason: '另一条留墓碑，不能凭空消失');
    final survivor = s.store.byId('local-1')!;
    expect(survivor.deleted, isFalse);
    expect(survivor.amountCents, 6650, reason: '合并不能把已识别的金额清成未识别');
    expect(survivor.manual, isTrue, reason: '手工确认过的标记要保留');
    expect(survivor.path, s.path, reason: '幸存者仍代表这个本机文件');
    final loser = s.store.byId('remote-1')!;
    expect(loser.deleted, isTrue);
    expect(loser.path, isEmpty, reason: '同一个文件不能同时挂两条记录');
    expect(r.message, contains('已合并'));

    // 幂等：再扫一次不该再合并、也不该新建
    final r2 = await s.scanner.scanAll();
    expect(s.store.count, 1);
    expect(r2.message, isNot(contains('已合并')));

    await deleteTempDirectory(s.root);
    await deleteTempDirectory(s.dirs.root);
  });

  test('两端同图但一方还没识别出金额：本轮不合并，只提示待人工确认', () async {
    final s = await scannedLocally();
    // 本机已识别；远端那条金额还是空（另一台设备没认出来）
    s.store.put(
      Bill(
        id: 'local-1',
        name: 'shot.png',
        path: s.path,
        amountCents: 6650,
        confidence: 0.95,
        manual: false,
        fileModified: s.modified,
        importedAt: 2000,
        updatedAt: 2000,
        size: s.size,
      ),
    );
    s.store.put(
      Bill(
        id: 'remote-1',
        name: 'shot.png',
        path: '',
        amountCents: null,
        confidence: 0,
        manual: false,
        fileModified: 1,
        importedAt: 1,
        updatedAt: 3000,
        size: s.size,
      ),
    );

    final r = await s.scanner.scanAll();

    expect(s.store.count, 2, reason: '金额没对上一律不合并（mergeBill 会把金额清空）');
    expect(
      s.store.byId('local-1')!.amountCents,
      6650,
      reason: '本机已识别的金额不能被清成未识别',
    );
    expect(s.store.byId('remote-1')!.deleted, isFalse);
    expect(s.store.byId('remote-1')!.path, isEmpty);
    expect(r.message, contains('未自动合并'));

    await deleteTempDirectory(s.root);
    await deleteTempDirectory(s.dirs.root);
  });

  test('两端同图但金额不同：不合并，两条金额都不动', () async {
    final s = await scannedLocally();
    s.store.put(
      Bill(
        id: 'local-1',
        name: 'shot.png',
        path: s.path,
        amountCents: 6650,
        confidence: 0.95,
        manual: false,
        fileModified: s.modified,
        importedAt: 2000,
        updatedAt: 2000,
        size: s.size,
      ),
    );
    s.store.put(
      Bill(
        id: 'remote-1',
        name: 'shot.png',
        path: '',
        amountCents: 6700,
        confidence: 0.95,
        manual: false,
        fileModified: 1,
        importedAt: 1,
        updatedAt: 1,
        size: s.size,
      ),
    );

    final r = await s.scanner.scanAll();

    expect(s.store.count, 2, reason: '金额不同说明有一条是错的，谁对谁错程序判断不了');
    expect(s.store.byId('local-1')!.amountCents, 6650);
    expect(s.store.byId('remote-1')!.amountCents, 6700);
    expect(s.store.byId('local-1')!.deleted, isFalse);
    expect(s.store.byId('remote-1')!.deleted, isFalse);
    expect(r.message, contains('未自动合并'));

    await deleteTempDirectory(s.root);
    await deleteTempDirectory(s.dirs.root);
  });

  test('两端 id 互换：幸存者仍是同一条（不会两边互相打成墓碑）', () async {
    // 两次跑用的是同一个「同图对」，只把谁是本机、谁是远端换一下。
    // 两台设备各跑一次时，若幸存者不同，两条记录会被**分别**打成墓碑，
    // 下一次同步两条都变成删除 —— 直接少一笔账。
    Future<void> runOnce({
      required String localId,
      required String remoteId,
    }) async {
      final s = await scannedLocally();
      s.store.put(
        Bill(
          id: localId,
          name: 'shot.png',
          path: s.path,
          amountCents: 6650,
          confidence: 0.95,
          manual: false,
          fileModified: s.modified,
          importedAt: 2000,
          updatedAt: 2000,
          size: s.size,
        ),
      );
      s.store.put(
        Bill(
          id: remoteId,
          name: 'shot.png',
          path: '',
          amountCents: 6650,
          confidence: 0.95,
          manual: false,
          fileModified: 1,
          importedAt: 1,
          updatedAt: 1,
          size: s.size,
        ),
      );

      await s.scanner.scanAll();

      expect(s.store.count, 1, reason: '同图必须收敛成一条');
      expect(
        s.store.byId('local-1')!.deleted,
        isFalse,
        reason: '幸存者必须是 id 字典序最小的那条，两端算出来要一致',
      );
      expect(s.store.byId('remote-1')!.deleted, isTrue);
      // 幸存者始终带本机路径（不管它是「本机记录」还是「远端记录」）
      expect(s.store.byId('local-1')!.path, s.path);

      await deleteTempDirectory(s.root);
      await deleteTempDirectory(s.dirs.root);
    }

    await runOnce(localId: 'local-1', remoteId: 'remote-1');
    await runOnce(localId: 'remote-1', remoteId: 'local-1');
  });
}
