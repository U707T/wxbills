import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wxbills/src/app/app_controller.dart';
import 'package:wxbills/src/data/app_dirs.dart';
import 'package:wxbills/src/data/store.dart';
import 'package:wxbills/src/model/bill.dart';
import 'package:wxbills/src/platform/photo_source.dart';

import 'support/temp_cleanup.dart';

/// 只读模式用例的最小图片源：记录调用次数，确认「只读时根本不该碰相册」。
class _CountingSource implements PhotoSource {
  _CountingSource(this.album);

  final Directory album;
  int listCalls = 0;
  int refreshCalls = 0;
  int thumbCalls = 0;

  @override
  bool get supportsRefreshDate => true;

  @override
  bool get supportsCopyImage => false;

  @override
  Future<bool> copyImage(String path) async => false;

  @override
  String get listError => '';

  @override
  String get loadError => '';

  @override
  Future<({String path, String name})?> pickFolder() async =>
      (path: album.path, name: 'album');

  @override
  Future<bool> folderExists(String folderPath) async => true;

  @override
  Future<List<PhotoRef>> listImages(
    String folderPath, {
    String folderId = '',
  }) async {
    listCalls++;
    final out = <PhotoRef>[];
    for (final e in album.listSync()) {
      if (e is! File) continue;
      out.add(
        PhotoRef(
          path: e.path,
          name: e.path.split(Platform.pathSeparator).last,
          modified: 1,
          size: e.lengthSync(),
          folderId: folderId,
          isSaf: false,
        ),
      );
    }
    return out;
  }

  @override
  Future<OcrImage?> loadForOcr(String path, {int maxDim = 1600}) async => null;

  @override
  Future<Uint8List?> makeThumbBytes(String path, {int maxDim = 256}) async {
    thumbCalls++;
    return Uint8List.fromList([1, 2, 3]);
  }

  @override
  Future<RefreshOutcome> refreshDate(String path, String? folderPath) async {
    refreshCalls++;
    return const RefreshOutcome(ok: true);
  }

  @override
  Future<int?> originalLength(String path) async => null;

  @override
  Future<Uint8List?> readOriginal(String path) async => null;
}

/// 坏数据文件 → 只读，且内存账本是空的。
///
/// 这是最危险的组合：`pruneThumbs()` / `pruneMedia()` 如果拿空账本当「保留清单」，
/// 会把账本仍在引用的缩略图和原图副本全部删掉。
Future<(Directory, AppDirs, BillStore)> readOnlyStore() async {
  final tmp = await Directory.systemTemp.createTemp('wxbills_readonly_guard');
  final dirs = AppDirs(tmp);
  await dirs.ensure();
  await dirs.dataFile.writeAsString('{ broken json');
  await dirs.thumbDir.create(recursive: true);
  await File('${dirs.thumbDir.path}/keep.jpg').writeAsBytes([1, 2, 3]);
  await dirs.mediaDir.create(recursive: true);
  await File('${dirs.mediaDir.path}/keep.png').writeAsBytes([4, 5, 6]);
  final store = BillStore(dirs);
  await store.load();
  return (tmp, dirs, store);
}

void main() {
  test('只读模式：pruneThumbs / pruneMedia 不删任何文件', () async {
    final (tmp, dirs, store) = await readOnlyStore();
    expect(store.readOnly, isTrue);
    expect(store.loadWarning, isNotEmpty);

    expect(await store.pruneThumbs(), 0);
    expect(await store.pruneMedia(), 0);
    expect(
      File('${dirs.thumbDir.path}/keep.jpg').existsSync(),
      isTrue,
      reason: '只读时内存账本是空的，绝不能按空清单删缩略图',
    );
    expect(File('${dirs.mediaDir.path}/keep.png').existsSync(), isTrue);

    await deleteTempDirectory(tmp);
  });

  test('只读模式：导入 / 扫描 / 同步 / 刷新日期入口全部被拦，不写文件', () async {
    final (tmp, dirs, store) = await readOnlyStore();
    final album = Directory('${tmp.path}/album')..createSync();
    File('${album.path}/a.png').writeAsBytesSync(List<int>.filled(10, 1));

    final source = _CountingSource(album);
    final c = AppController(dirs: dirs, store: store, source: source);
    await c.init();
    final dataBefore = await dirs.dataFile.readAsString();

    // 1) 导入相册：不能把目录留在内存里（否则下次操作会以为「已导入」），
    //    更不能触发扫描去写缩略图。
    await c.addFolder();
    expect(store.folders, isEmpty, reason: '只读模式不该把导入的目录当作成功');
    expect(source.listCalls, 0);
    expect(c.toast, contains('只读模式'));

    // 2) 扫描：即便内存里已经有一个目录，也不该列相册 / 写缩略图。
    store.addFolder(album.path, 'album');
    await c.scan();
    expect(source.listCalls, 0, reason: '只读模式不该去列相册目录');
    expect(source.thumbCalls, 0, reason: '只读模式不该写缩略图文件');
    expect(c.toast, contains('只读模式'));

    // 3) 同步：配了地址也不该发请求、不该记录同步结果。
    store.setSync(
      const SyncConfig(
        url: 'http://127.0.0.1:1/dav',
        username: 'u',
        password: 'p',
      ),
    );
    await c.runSync();
    expect(store.sync.lastSyncAt, 0, reason: '只读模式不该发起同步');
    expect(store.sync.lastSyncMessage, isEmpty);
    expect(c.toast, contains('只读模式'));

    // 4) 刷新日期：不该碰相册的 MediaStore 记录。
    await c.refreshDates([
      const Bill(
        id: 'x',
        name: 'a.png',
        path: '',
        amountCents: 100,
        confidence: 1,
        manual: false,
        fileModified: 1,
        importedAt: 1,
        updatedAt: 1,
      ),
    ]);
    expect(source.refreshCalls, 0);
    expect(c.toast, contains('只读模式'));

    expect(
      await dirs.dataFile.readAsString(),
      dataBefore,
      reason: '任何入口都不该改写损坏账本的现场',
    );
    expect(File('${dirs.thumbDir.path}/a.jpg').existsSync(), isFalse);

    await deleteTempDirectory(tmp);
  });
}
