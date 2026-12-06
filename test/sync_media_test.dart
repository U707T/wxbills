import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wxbills/src/data/app_dirs.dart';
import 'package:wxbills/src/data/store.dart';
import 'package:wxbills/src/model/bill.dart';
import 'package:wxbills/src/platform/photo_source.dart';
import 'package:wxbills/src/webdav/sync.dart';

import 'support/temp_cleanup.dart';
import 'support/test_dav_server.dart';

/// 只实现「读原图」的桌面替身：原图同步真正需要的唯一平台能力。
class _FileSource implements PhotoSource {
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
  Future<int?> originalLength(String path) async {
    try {
      return await File(path).length();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<Uint8List?> readOriginal(String path) async {
    try {
      final f = File(path);
      if (!await f.exists()) return null;
      return await f.readAsBytes();
    } catch (_) {
      return null;
    }
  }
}

Future<(Directory, AppDirs, BillStore)> newDevice(String label) async {
  final tmp = await Directory.systemTemp.createTemp('wxbills_media_$label');
  final dirs = AppDirs(tmp);
  await dirs.ensure();
  final store = BillStore(dirs);
  await store.load();
  return (tmp, dirs, store);
}

SyncConfig cfgFor(TestDavServer server) => SyncConfig(
  url: server.url,
  username: 'alice',
  password: 'secret',
  autoSync: false,
);

Bill makeBill({
  required String id,
  int updatedAt = 1000,
  String name = 'a.png',
  String path = '',
  String thumb = '',
}) => Bill(
  id: id,
  name: name,
  path: path,
  amountCents: 2450,
  confidence: 0.95,
  manual: false,
  fileModified: updatedAt,
  importedAt: updatedAt,
  updatedAt: updatedAt,
  thumb: thumb,
);

void main() {
  late TestDavServer server;
  final tmpDirs = <Directory>[];

  setUp(() async {
    server = await TestDavServer.start();
  });

  tearDown(() async {
    await server.stop();
    for (final d in tmpDirs) {
      await deleteTempDirectory(d);
    }
    tmpDirs.clear();
  });

  Future<(Directory, AppDirs, BillStore)> device(String label) async {
    final r = await newDevice(label);
    tmpDirs.add(r.$1);
    return r;
  }

  /// 第一台设备上传一条记录 + 缩略图（+ 可选原图）。
  test('缩略图先于快照上传：另一台设备本轮就能拿到图，不用等下一轮', () async {
    final (tmpA, dirsA, a) = await device('order');
    a.setSync(cfgFor(server));
    final sourceDir = Directory('${tmpA.path}/album')..createSync();
    final shot = File('${sourceDir.path}/a.png')
      ..writeAsBytesSync(List<int>.filled(400, 5));
    await dirsA.thumbFile('t1.jpg').writeAsBytes(List<int>.filled(120, 7));
    a.put(makeBill(id: 'x', name: 'a.png', path: shot.path, thumb: 't1.jpg'));
    await a.save();

    final r = await SyncEngine(a, source: _FileSource()).run();
    expect(r.ok, isTrue, reason: r.message);

    final log = server.requestLog;
    final thumbPut = log.indexOf('PUT ${server.root}/thumbs/t1.jpg');
    final snapshotPut = log.indexOf('PUT ${server.root}/bills.json');
    expect(thumbPut, greaterThanOrEqualTo(0), reason: '缩略图应该被上传');
    expect(snapshotPut, greaterThanOrEqualTo(0), reason: '快照应该被上传');
    expect(
      thumbPut,
      lessThan(snapshotPut),
      reason: '缩略图必须排在快照之前：快照一写，另一台设备就会照着名字来下载',
    );

    // 另一台设备只同步一轮就能拿到缩略图
    final (_, dirsB, b) = await device('order-b');
    b.setSync(cfgFor(server));
    expect((await SyncEngine(b).run()).ok, isTrue);
    expect(await b.readThumb('t1.jpg'), isNotNull);
    expect(
      server.getCount('${server.root}/thumbs/t1.jpg'),
      1,
      reason: '一轮同步就该下载到，不需要第二轮补',
    );
    await deleteTempDirectory(dirsA.root);
    await deleteTempDirectory(dirsB.root);
  });

  test('缩略图收敛方向：本机记录更新时上传本地新版，不被旧远端图盖掉', () async {
    // A：远端先有一版旧记录（updatedAt 1000）与旧缩略图（100 字节）
    final (tmpA, dirsA, a) = await device('thumb-newer-a');
    a.setSync(cfgFor(server));
    await dirsA.thumbFile('t1.jpg').writeAsBytes(List<int>.filled(100, 1));
    a.put(makeBill(id: 'x', updatedAt: 1000, thumb: 't1.jpg'));
    await a.save();
    expect((await SyncEngine(a).run()).ok, isTrue);

    // B：拉下来之后记录被更新（updatedAt 2000），本地缩略图是新生成的 300 字节
    final (_, dirsB, b) = await device('thumb-newer-b');
    b.setSync(cfgFor(server));
    expect((await SyncEngine(b).run()).ok, isTrue);
    b.put(makeBill(id: 'x', updatedAt: 2000, thumb: 't1.jpg'));
    await dirsB.thumbFile('t1.jpg').writeAsBytes(List<int>.filled(300, 9));
    await b.save();

    final r = await SyncEngine(b).run();
    expect(r.ok, isTrue, reason: r.message);
    expect(
      (server.getFile('${server.root}/thumbs/t1.jpg'))!.length,
      300,
      reason: '本机记录更新时，远端缩略图应被本地新版替换',
    );
    expect(
      (await dirsB.thumbFile('t1.jpg').readAsBytes()).length,
      300,
      reason: '本地新版不能被旧远端图覆盖',
    );
    expect(r.message, contains('上传缩略图'), reason: r.message);

    await deleteTempDirectory(dirsA.root);
    await deleteTempDirectory(dirsB.root);
  });

  test('缩略图收敛方向：记录时间相同的冲突以远端为准下载（保证收敛）', () async {
    final (tmpA, dirsA, a) = await device('thumb-same-a');
    a.setSync(cfgFor(server));
    await dirsA.thumbFile('t1.jpg').writeAsBytes(List<int>.filled(100, 1));
    a.put(makeBill(id: 'x', updatedAt: 1000, thumb: 't1.jpg'));
    await a.save();
    expect((await SyncEngine(a).run()).ok, isTrue);

    final (_, dirsB, b) = await device('thumb-same-b');
    b.setSync(cfgFor(server));
    expect((await SyncEngine(b).run()).ok, isTrue);
    // 记录没变，只是本地缩略图内容不同（例如旧版本生成的）
    await dirsB.thumbFile('t1.jpg').writeAsBytes(List<int>.filled(300, 9));

    final r = await SyncEngine(b).run();
    expect(r.ok, isTrue, reason: r.message);
    expect(
      (await dirsB.thumbFile('t1.jpg').readAsBytes()).length,
      100,
      reason: '时间相同应下载远端版本，否则两端每轮互相覆盖、永远收敛不了',
    );
    expect((server.getFile('${server.root}/thumbs/t1.jpg'))!.length, 100);

    await deleteTempDirectory(dirsA.root);
    await deleteTempDirectory(dirsB.root);
  });

  test('远端孤儿清理：删掉记录后远端缩略图与原图都被删除', () async {
    final (tmpA, dirsA, a) = await device('orphan');
    a.setSync(cfgFor(server));
    final album = Directory('${tmpA.path}/album')..createSync();
    final original = File('${album.path}/a.png')
      ..writeAsBytesSync(List<int>.filled(4000, 6));
    await dirsA.thumbFile('x.jpg').writeAsBytes(List<int>.filled(120, 7));
    a.put(
      makeBill(
        id: 'x',
        name: 'a.png',
        path: original.path,
        thumb: 'x.jpg',
      ),
    );
    await a.save();
    expect(
      (await SyncEngine(a, source: _FileSource()).run()).ok,
      isTrue,
      reason: '首次同步应该把缩略图与原图都传上去',
    );
    expect(server.getFile('${server.root}/thumbs/x.jpg'), isNotNull);
    expect(server.getFile('${server.root}/photos/x.png'), isNotNull);

    // 用户删掉这条记录 → 快照里只剩墓碑，远端文件不再被引用
    a.remove('x');
    await a.save();
    final r = await SyncEngine(a, source: _FileSource()).run();

    expect(r.ok, isTrue, reason: r.message);
    expect(
      server.getFile('${server.root}/thumbs/x.jpg'),
      isNull,
      reason: '没人引用的远端缩略图要清掉，否则网盘配额会被慢慢吃光',
    );
    expect(
      server.getFile('${server.root}/photos/x.png'),
      isNull,
      reason: '没人引用的远端原图要清掉（这是配额大头）',
    );
    expect(r.message, contains('清理远端孤儿文件'), reason: r.message);

    await deleteTempDirectory(dirsA.root);
  });

  test('远端孤儿清理：目录列不出来时一个都不删', () async {
    final (tmpA, dirsA, a) = await device('orphan-no-list');
    a.setSync(cfgFor(server));
    await dirsA.thumbFile('x.jpg').writeAsBytes(List<int>.filled(120, 7));
    a.put(makeBill(id: 'x', thumb: 'x.jpg'));
    await a.save();
    expect((await SyncEngine(a).run()).ok, isTrue);
    expect(server.getFile('${server.root}/thumbs/x.jpg'), isNotNull);

    a.remove('x');
    await a.save();
    // 缩略图目录读不出来：不能把「没看到引用」当成「都是孤儿」
    server.failListPrefixes.add('${server.root}/thumbs');
    final r = await SyncEngine(a).run();

    expect(r.ok, isTrue, reason: r.message);
    expect(
      server.getFile('${server.root}/thumbs/x.jpg'),
      isNotNull,
      reason: '列举失败时绝不能删远端文件',
    );
    expect(r.message, contains('跳过缩略图同步'), reason: r.message);

    await deleteTempDirectory(dirsA.root);
  });

  test('远端孤儿清理：太新的孤儿文件这一轮不删（防另一台设备刚传完还没写快照）', () async {
    final (tmpA, dirsA, a) = await device('orphan-fresh');
    a.setSync(cfgFor(server));
    await dirsA.thumbFile('x.jpg').writeAsBytes(List<int>.filled(120, 7));
    a.put(makeBill(id: 'x', thumb: 'x.jpg'));
    await a.save();
    expect((await SyncEngine(a).run()).ok, isTrue);

    a.remove('x');
    await a.save();
    // 服务端把「最后修改时间」报成现在：可能是另一台设备正在上传，保守跳过
    server.freshLastModified = true;
    final r = await SyncEngine(a).run();

    expect(r.ok, isTrue, reason: r.message);
    expect(
      server.getFile('${server.root}/thumbs/x.jpg'),
      isNotNull,
      reason: '刚上传的文件可能是另一台设备的中间态，这一轮不能删',
    );
    expect(r.message, isNot(contains('清理远端孤儿文件')), reason: r.message);

    await deleteTempDirectory(dirsA.root);
  });
}
