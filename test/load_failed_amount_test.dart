import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wxbills/src/data/app_dirs.dart';
import 'package:wxbills/src/data/scanner.dart';
import 'package:wxbills/src/data/store.dart';
import 'package:wxbills/src/model/bill.dart';
import 'package:wxbills/src/platform/photo_source.dart';

/// 固定列目录、但图片读取失败的扫描源。
class _UnreadableSource implements PhotoSource {
  @override
  bool get supportsRefreshDate => false;
  @override
  bool get supportsCopyImage => false;
  @override
  String get listError => '';
  @override
  String get loadError => '';
  @override
  Future<bool> copyImage(String path) async => false;
  @override
  Future<({String path, String name})?> pickFolder() async => null;
  @override
  Future<bool> folderExists(String folderPath) async => true;
  @override
  Future<List<PhotoRef>> listImages(String folderPath, {String folderId = ''}) async => [
        PhotoRef(path: '/album/pay.png', name: 'pay.png', modified: 2, size: 12, folderId: folderId),
      ];
  @override
  Future<OcrImage?> loadForOcr(String path, {int maxDim = 1600}) async => null;
  @override
  Future<Uint8List?> makeThumbBytes(String path, {int maxDim = 256}) async => null;
  @override
  Future<RefreshOutcome> refreshDate(String path, String? folderPath) async =>
      const RefreshOutcome(ok: false);
  @override
  Future<int?> originalLength(String path) async => null;
  @override
  Future<Uint8List?> readOriginal(String path) async => null;
}

Future<(Directory, AppDirs, BillStore)> _setup() async {
  final tmp = await Directory.systemTemp.createTemp('wxbills_unreadable_amount');
  final dirs = AppDirs(tmp);
  await dirs.ensure();
  final store = BillStore(dirs);
  await store.load();
  store.addFolder('/album', 'album');
  final folderId = store.folders.single.id;
  store.put(Bill(
    id: 'keep-money',
    name: 'pay.png',
    path: '/album/pay.png',
    amountCents: 12345,
    confidence: 0.93,
    manual: false,
    fileModified: 1,
    importedAt: 10,
    updatedAt: 111,
    note: '识别后的备注',
    folder: folderId,
  ));
  await store.save();
  return (tmp, dirs, store);
}

void main() {
  test('重新识别时读图失败保留已识别金额/置信度/updatedAt', () async {
    final (tmp, dirs, store) = await _setup();
    try {
      final before = store.byId('keep-money')!;
      final result = await Scanner(
        store: store,
        source: _UnreadableSource(),
        dirs: dirs,
      ).scanAll(forceRecheck: true);

      final after = store.byId('keep-money')!;
      expect(result.loadFailed, 1);
      expect(after.amountCents, 12345);
      expect(after.confidence, 0.93);
      expect(after.updatedAt, before.updatedAt, reason: '读图故障不是真正修改，不应 LWW 覆盖另一台');
      expect(after.note, '识别后的备注');
      expect(result.message, contains('已保留 1 条原有金额'));
    } finally {
      await tmp.delete(recursive: true);
    }
  });
}
