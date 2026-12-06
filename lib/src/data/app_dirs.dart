import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 应用私有目录布局。
///
/// ```
/// <support>/data.json          收款单 + 目录 + 设置（单文件快照）
/// <support>/thumbs/<id>.jpg    缩略图（随 WebDAV 同步）
/// <support>/cache/             扫描时的临时文件
/// <support>/copy/<原名>.jpg    复制图片时交给剪贴板的文件（没有原图时用缩略图生成）
/// <support>/media/<id>.<ext>   从同步下载的原图（完整尺寸，供复制 / 重识别）
/// <support>/export/            「导出 CSV / 备份账本」的产物（用户可见，不自动清理）
/// ```
class AppDirs {
  AppDirs(this.root);

  final Directory root;

  /// 只解析目录布局，**不创建目录**。
  ///
  /// 创建目录的职责只有一处：`BillStore.load()` 里的 `dirs.ensure()`——那里失败会
  /// 进入只读模式并把原因摊给用户。以前这里也 `create(recursive: true)`，而且发生在
  /// `runApp()` 之前：磁盘满 / 配额 / 安全软件把目录拦成文件时，异常直接抛出，
  /// 窗口只剩启动白屏，3.0.2 的只读护栏根本走不到。
  static Future<AppDirs> resolve() async {
    final base = await getApplicationSupportDirectory();
    return AppDirs(Directory(p.join(base.path, 'wxbills')));
  }

  File get dataFile => File(p.join(root.path, 'data.json'));

  Directory get thumbDir => Directory(p.join(root.path, 'thumbs'));

  Directory get cacheDir => Directory(p.join(root.path, 'cache'));

  /// 「复制图片」交给剪贴板的文件放在这里。
  ///
  /// 不用 cache：Windows 的存储感知 / 清理工具会删 cache 里的东西，
  /// 而剪贴板里的文件是**按路径延迟读取**的——用户复制完过一会儿再粘贴，
  /// 文件必须还在。这里自己按天数清理（见 `copy_plan.dart`）。
  Directory get copyDir => Directory(p.join(root.path, 'copy'));

  /// 从 WebDAV 下载的原图。文件名是 `<id>.<ext>`（与记录里的 `photo` 字段一致）。
  ///
  /// 刻意不放进 thumbs：缩略图会被 `pruneThumbs` 按「有没有记录」清掉，
  /// 而原图体积大、重新下载代价高，清理策略要单独一套。
  Directory get mediaDir => Directory(p.join(root.path, 'media'));

  /// 「导出 CSV / 备份账本」写到这里。
  ///
  /// 刻意不放进 `copy/`：那个目录会被复制图片的 7 天清理顺手删掉，
  /// 而用户导出的对账文件不应该自己消失。也不放进 `cache/`：系统清理工具会动它。
  Directory get exportDir => Directory(p.join(root.path, 'export'));

  Future<void> ensure() async {
    await root.create(recursive: true);
    await thumbDir.create(recursive: true);
    await cacheDir.create(recursive: true);
  }

  File thumbFile(String name) => File(p.join(thumbDir.path, name));

  File copyFile(String name) => File(p.join(copyDir.path, name));

  File mediaFile(String name) => File(p.join(mediaDir.path, name));
}
