import 'dart:io';

import 'package:path/path.dart' as p;

import '../model/bill.dart';
import '../ocr/amount_reader.dart';
import '../platform/photo_source.dart';
import 'app_dirs.dart';
import 'store.dart';

/// 扫描进度。
class ScanProgress {
  const ScanProgress({
    this.total = 0,
    this.done = 0,
    this.updated = 0,
    this.failed = 0,
    this.loadFailed = 0,
    this.retried = 0,
    this.currentName = '',
    this.finished = false,
    this.message = '',
  });

  final int total;
  final int done;

  /// 本次新增或金额有更新的条数。
  final int updated;

  /// 识别跑完但没得出金额（可能图里没有金额，也可能版式不认识）。
  final int failed;

  /// 连图片都没读出来（HEIC 解不了 / 权限被撤 / 大图 OOM）。和 [failed] 分开算，
  /// 因为处理方式完全不同：前者要查来源和解码，后者才需要调识别。
  final int loadFailed;

  /// 本次重新走了一遍识别流程的已有记录数（含「重新识别全部」与未识别重试）。
  final int retried;

  final String currentName;
  final bool finished;
  final String message;

  double get fraction => total <= 0 ? 0 : (done / total).clamp(0.0, 1.0);
}

/// 扫描图片来源目录，识别新图片的金额并入库。
///
/// 增量策略（沿用原版）：用「文件修改时间」判断是否变化，
/// 已入库且没变就直接跳过，所以第二次扫描几百张图也是秒级。
///
/// 与旧版的三个重要差别：
///  1. 主键改成跨设备稳定的 [Bill.id]（按本机路径查已有记录，不再依赖 SQLite 唯一索引）；
///  2. 手工确认过的金额**永不**被自动识别覆盖（原版的静默数据丢失问题）；
///  3. 顺手生成缩略图并落盘，这样 WebDAV 同步到另一台设备也能看到图；
///  4. 用户删掉的记录（墓碑）不会被后续扫描「复活」，列目录失败的目录也不参与清理。
class Scanner {
  Scanner({
    required this.store,
    required this.source,
    required this.dirs,
  });

  final BillStore store;
  final PhotoSource source;
  final AppDirs dirs;

  bool _cancelled = false;

  void cancel() => _cancelled = true;

  /// 扫描全部已授权目录。
  ///
  /// [forceRecheck] 为 true 时忽略修改时间，全部重新识别（「重新识别全部」）。
  /// [retryUnrecognized] 为 true 时，**没识别出金额的旧记录也会重试**——
  /// 文件没改过不代表当时识别成功（Android SAF 的 lastModified 还可能恒为 0，
  /// 只按时间判会永久跳过）。启动时的静默扫描传 false，避免每次开机全量重算。
  Future<ScanProgress> scanAll({
    void Function(ScanProgress)? onProgress,
    bool forceRecheck = false,
    bool retryUnrecognized = true,
  }) async {
    _cancelled = false;
    final folders = store.folders;
    if (folders.isEmpty) {
      return const ScanProgress(finished: true, message: '还没有导入相册文件夹');
    }

    // 1) 列目录
    //
    // 按目录记录成败：列失败的目录**既不做识别、也不参与收尾清理**。
    // 否则一次 SAF 超时 / 授权抖动，就会让这个目录下所有记录都不在「还活着」集合里，
    // 收尾时被打成墓碑并同步出去——等于一次超时删掉整本账。
    onProgress?.call(const ScanProgress(message: '正在列目录…'));
    final perFolder = <String, List<PhotoRef>>{};
    final failedFolders = <String>{};
    var listErrorHint = '';
    for (final f in folders) {
      if (_cancelled) break;
      try {
        final refs = await source.listImages(f.path, folderId: f.id);
        perFolder[f.id] = refs;
        // 平台层部分失败时不会抛异常（例如 SAF 里某个子目录读不到），
        // 只看返回值就会把「没列出来」误判成「文件没了」。这里必须认这个信号。
        if (source.listError.isNotEmpty) {
          failedFolders.add(f.id);
          listErrorHint = source.listError;
        }
      } catch (e) {
        failedFolders.add(f.id);
        if (listErrorHint.isEmpty) listErrorHint = '$e';
      }
    }
    // 去重（同一张图可能被多个目录包含）
    final unique = <String, PhotoRef>{};
    for (final refs in perFolder.values) {
      for (final r in refs) {
        unique.putIfAbsent(r.path, () => r);
      }
    }
    final all = unique.values.toList();

    // 2) 建索引：本机路径 → 已有记录
    final byPath = <String, Bill>{};
    for (final b in store.allIncludingDeleted) {
      if (b.path.isNotEmpty) byPath[b.path] = b;
    }

    // 2.5) 文件改名 / 移动：先把「路径消失的旧记录」和「本次新出现的路径」配对。
    //
    // 记录在本机的身份是 path 字符串，文件一改名就会被当成「旧文件消失 + 新文件出现」：
    // 旧记录打墓碑、新记录重建，用户填过的手工金额/备注/「手动」标记会永久留在墓碑里，
    // 墓碑再按删除优先同步到另一台设备 —— 属于不可恢复的用户数据损失。
    // 这里在识别与收尾清理之前先按文件指纹把旧记录接回新路径（见 [_reassociate]）。
    var reassociated = 0;
    var claimed = 0;
    var merged = 0;
    var mergedLocal = 0;
    var pendingDuplicate = 0;
    final pendingDuplicateNames = <String>[];
    final alias = <String, Bill>{};
    if (!_cancelled) {
      final re = await _reassociate(all, byPath, failedFolders);
      reassociated = re.reassociated;
      claimed = re.claimed;
      merged = re.merged;
      mergedLocal = re.mergedLocal;
      pendingDuplicate = re.pendingDuplicate;
      pendingDuplicateNames.addAll(re.pendingNames);
      alias.addAll(re.byNewPath);
    }

    var done = 0;
    var updated = 0;
    var failed = 0;
    var loadFailed = 0;
    var preservedOnLoadFailure = 0;
    var retried = 0;
    // 每 10 张全量重写快照在几百条记录时是明显浪费，改成「按时间节流」。
    var lastSaveAt = 0;

    for (final ref in all) {
      if (_cancelled) break;
      done++;
      final prev = byPath[ref.path] ?? alias[ref.path];
      // 用户已经显式删除过这条记录：扫描不得推翻它。
      // 原文件还在磁盘上（删除只写墓碑），照旧重识别就会把它「复活」成正常记录。
      if (prev != null && prev.deleted) continue;
      // 上次没识别出金额（且不是手工填的）：必须再试一次。
      final retry = retryUnrecognized &&
          prev != null &&
          prev.amountCents == null &&
          !prev.manual;
      final unchanged = !forceRecheck &&
          !retry &&
          prev != null &&
          prev.fileModified == ref.modified;

      if (unchanged) {
        // 文件元信息补写：老版本记录没有 size（升级前存的），顺手补齐，
        // 否则以后改名/移动会永远配不上；path 不变但显示名变（SAF 里改名）也在这里同步。
        // 不刷新 updatedAt：这些是本机文件属性，不是内容修改。
        var cur = prev;
        if (cur.name != ref.name || cur.size != ref.size) {
          cur = cur.copyWith(name: ref.name, size: ref.size);
          store.put(cur);
        }
        // 缩略图缺失必须补一次：上次生成失败（大图 OOM / 系统缩略图被限流）时
        // 文件没改过，只按修改时间判断会让这条记录永远没有图。
        if (cur.thumb.isEmpty) {
          final thumb = await _ensureThumb(ref, cur.id);
          if (thumb.isNotEmpty && _stillOwned(cur)) {
            store.put(cur.copyWith(
              thumb: thumb,
              updatedAt: DateTime.now().millisecondsSinceEpoch,
            ));
            updated++;
          }
        }
        if (done % 20 == 0 || done == all.length) {
          onProgress?.call(ScanProgress(
            total: all.length,
            done: done,
            updated: updated,
            failed: failed,
            loadFailed: loadFailed,
            retried: retried,
            currentName: ref.name,
          ));
        }
        continue;
      }

      onProgress?.call(ScanProgress(
        total: all.length,
        done: done - 1,
        updated: updated,
        failed: failed,
        loadFailed: loadFailed,
        retried: retried,
        currentName: ref.name,
      ));

      final id = prev?.id ?? newId();
      if (prev != null) retried++;
      final outcome = await _recognize(ref, id);
      if (outcome.loadFailed) loadFailed++;
      final now = DateTime.now().millisecondsSinceEpoch;

      if (prev == null) {
        // 新图片
        final bill = Bill(
          id: id,
          name: ref.name,
          path: ref.path,
          amountCents: outcome.cents,
          confidence: outcome.confidence,
          manual: false,
          fileModified: ref.modified,
          importedAt: now,
          updatedAt: now,
          folder: ref.folderId,
          thumb: outcome.thumb,
          size: ref.size,
        );
        store.put(bill);
        byPath[ref.path] = bill;
        updated++;
        if (outcome.cents == null) failed++;
      } else if (prev.manual) {
        // 手工确认过：只刷新文件元信息与缩略图，金额/备注绝不动
        if (!_stillOwned(prev)) continue;
        final needsThumb = prev.thumb.isEmpty && outcome.thumb.isNotEmpty;
        final next = prev.copyWith(
          name: ref.name,
          fileModified: ref.modified,
          size: ref.size,
          deleted: false,
          thumb: needsThumb ? outcome.thumb : prev.thumb,
          // 只有缩略图是新补的才算「改动」，否则不动 updatedAt，
          // 免得「只是重新扫描」就把记录标成刚改过、在同步里压过别的设备
          updatedAt: needsThumb ? now : prev.updatedAt,
        );
        store.put(next);
        if (needsThumb) updated++;
      } else {
        // 识别是异步的：这期间用户可能已经手改了金额或删了这条记录。
        // 那种情况下扫描必须让位，不能拿旧快照把它写回去。
        if (!_stillOwned(prev)) continue;
        if (outcome.loadFailed && prev.amountCents != null) {
          // 读图失败（HEIC 解码/SAF 授权/OOM）!= 「读到了但识别不出金额」。
          // 已有自动识别金额必须保留，且不能刷新 updatedAt：否则会把这次读图故障
          // 当成新账单修改，通过 LWW 同步把另一台设备正确的金额也清成 null。
          store.put(prev.copyWith(
            name: ref.name,
            fileModified: ref.modified,
            size: ref.size,
            deleted: false,
            thumb: outcome.thumb.isEmpty ? prev.thumb : outcome.thumb,
          ));
          preservedOnLoadFailure++;
          failed++;
          continue;
        }
        final next = prev.copyWith(
          name: ref.name,
          amountCents: outcome.cents,
          confidence: outcome.confidence,
          fileModified: ref.modified,
          size: ref.size,
          deleted: false,
          thumb: outcome.thumb.isEmpty ? prev.thumb : outcome.thumb,
        );
        if (next.amountCents != prev.amountCents ||
            next.confidence != prev.confidence ||
            next.thumb != prev.thumb) {
          store.put(next.copyWith(updatedAt: now));
          updated++;
        } else {
          store.put(next);
        }
        if (outcome.cents == null) failed++;
      }

      // 落盘按时间节流：几百条记录时「每 10 张全量重写一次 JSON」是纯浪费
      // （1000 张就是 100 次序列化 + 写盘），改成最多 4 秒一次。
      final saveNow = DateTime.now().millisecondsSinceEpoch;
      if (saveNow - lastSaveAt > 4000) {
        lastSaveAt = saveNow;
        await store.save();
      }
    }

    // 3) 清理已从磁盘消失的文件（软删除，让删除能同步出去）
    //
    // 三个前提全部满足才允许打墓碑：目录列成功、记录属于本机某个目录、目录当前可访问。
    // 中途被取消时整段跳过（列表可能是半截的）。
    if (!_cancelled) {
      final alive = all.map((r) => r.path).toSet();
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final b in store.allIncludingDeleted.toList()) {
        if (b.deleted || b.path.isEmpty) continue;
        if (alive.contains(b.path)) continue;
        final folder = store.folderOf(b);
        if (folder == null) continue;
        if (failedFolders.contains(folder.id)) continue;
        if (!await source.folderExists(folder.path)) continue;
        store.put(b.copyWith(deleted: true, updatedAt: now));
      }
    }

    // 被用户点「停止」时这一轮并不完整（列目录/识别都可能只跑了半截），
    // 不能刷新「上次扫描」时间：否则主界面会出现「上次扫描 刚刚 · 更新 N 张」，
    // 时间来自本轮、N 却是中断时的半截数字（见 B2）。
    if (!_cancelled) {
      for (final f in folders) {
        store.touchFolder(f.id, DateTime.now().millisecondsSinceEpoch);
      }
    }
    // 墓碑不能在这里单独清：只清本机的话，下一次同步会把远端的墓碑原样合并回来
    // （清理等于没做）。过期墓碑的清理放在 SyncEngine.run() 里，随合并结果一起
    // 写回远端，两端才会真正变小。
    await store.save();
    await store.pruneThumbs();
    // 同步下来的原图副本也跟着记录走：记录没了就删掉，别白占几百 MB
    await store.pruneMedia();

    final parts = <String>['共 ${all.length} 张，更新 $updated 张'];
    if (reassociated > 0) parts.add('$reassociated 条记录按新路径重新关联');
    if (claimed > 0) parts.add('$claimed 条其他设备的记录认领了新图片');
    if (merged > 0) parts.add('$merged 条跨设备重复记录已合并');
    if (mergedLocal > 0) {
      parts.add('$mergedLocal 条重复记录已合并（同一张图在两个目录里各有一份）');
    }
    if (pendingDuplicate > 0) {
      // 不自动合并就必须说出来：不说的话用户只会看到「同一张收款单怎么有两行」，
      // 而合计已经翻倍了。
      final names = pendingDuplicateNames.isEmpty
          ? ''
          : '（如 ${pendingDuplicateNames.join(' / ')}）';
      parts.add('$pendingDuplicate 张同名同大小的记录金额对不上'
          '（一方未识别或金额不同），未自动合并，请人工确认重复$names');
    }
    if (failed > 0) parts.add('$failed 张未识别');
    if (loadFailed > 0) {
      parts.add(
        '$loadFailed 张图片读取失败'
        '${preservedOnLoadFailure > 0 ? '；已保留 $preservedOnLoadFailure 条原有金额' : ''}',
      );
    }
    if (failedFolders.isNotEmpty) {
      final hint = listErrorHint.length > 80
          ? '${listErrorHint.substring(0, 80)}…'
          : listErrorHint;
      parts.add('${failedFolders.length} 个目录读取失败，已跳过清理'
          '${hint.isEmpty ? '' : '（$hint）'}');
    }
    final msg = parts.join('，');
    final result = ScanProgress(
      total: all.length,
      done: done,
      updated: updated,
      failed: failed,
      loadFailed: loadFailed,
      retried: retried,
      finished: true,
      message: msg,
    );
    onProgress?.call(result);
    return result;
  }

  /// 「同一个文件换了路径」再关联 + 跨设备同一张图的认领与合并。
  ///
  /// 返回 新路径 → 记录 的映射，扫描主循环据此跳过重建；写回时**不刷新 updatedAt**
  /// （path/folder/size 是本机文件属性，不是内容修改），所以不会借 LWW 把另一台
  /// 设备上更新的金额/备注冲掉，也不会产生新的墓碑。
  ///
  /// 合并段是唯一会打墓碑的地方（同图两条记录必须收敛成一条）；墓碑清空 path，
  /// 幸存者沿用 `mergeBill` 的 LWW 语义，见下方注释。
  Future<_ReassociateResult> _reassociate(
    List<PhotoRef> all,
    Map<String, Bill> byPath,
    Set<String> failedFolders,
  ) async {
    final alive = all.map((r) => r.path).toSet();
    // 本次列目录里「本机还没有记录」的路径 = 疑似新出现的图片（可能刚改名/刚移动过来）。
    final fresh = all.where((r) => byPath[r.path] == null).toList();
    // 另一台设备同步来的记录：`path` 是设备私有字段，同步进来时被清空。
    //
    // 这一段要提前算，是因为下面的「同图合并」**不能**跟着 `fresh` 一起提前返回：
    // 两台设备各自先扫描、之后才配同步时，本机这条记录早就有 path 了，`fresh` 是空的，
    // 但同一张图在两边仍然是两条 id 不同的记录（见本函数末尾的合并段）。
    final remoteOnly = <Bill>[
      for (final b in store.allIncludingDeleted)
        if (!b.deleted && b.path.isEmpty && b.size > 0 && b.name.isNotEmpty) b,
    ];

    // 本机两个目录里各有一份同一张图（两条记录**都有** path）：这与「路径消失 /
    // 跨设备重复」是两回事，任何时候都可能存在，所以先单独收敛一次。
    // 必须在下面的早退之前跑：相册和备份目录都被导入时，扫描的常态就是
    // `fresh` 和 `remoteOnly` 都为空，早退会把本机重复原样留在账本里。
    var mergedLocal = 0;
    var pendingDuplicate = 0;
    final pendingNames = <String>[];
    mergedLocal = _mergeLocalDuplicates(byPath, alive, (name) {
      pendingDuplicate++;
      if (pendingNames.length < 2) pendingNames.add(name);
    }).merged;

    if (fresh.isEmpty && remoteOnly.isEmpty) {
      return _ReassociateResult(
        mergedLocal: mergedLocal,
        pendingDuplicate: pendingDuplicate,
        pendingNames: pendingNames,
      );
    }

    // 旧的「路径消失」候选。三个前提缺一不可，否则「不在列表里」不代表文件换了路径：
    //  1. 记录属于本机某个目录（别的设备同步来的路径本来就不在本机）；
    //  2. 该目录本轮列目录成功（列失败时列表是残缺的）；
    //  3. 目录当前可访问（U 盘拔了 / 授权被撤）。
    final missing = <Bill>[];
    final dirCache = <String, bool>{};
    for (final b in store.allIncludingDeleted) {
      if (b.deleted || b.path.isEmpty) continue;
      if (alive.contains(b.path)) continue;
      final folder = store.folderOf(b);
      if (folder == null) continue;
      if (failedFolders.contains(folder.id)) continue;
      var dirOk = dirCache[folder.path];
      if (dirOk == null) {
        dirOk = await source.folderExists(folder.path);
        dirCache[folder.path] = dirOk;
      }
      if (!dirOk) continue;
      missing.add(b);
    }
    var reassociated = 0;
    final byNewPath = <String, Bill>{};
    for (final (old, ref) in _matchMovedFiles(missing, fresh)) {
      final next = old.copyWith(
        path: ref.path,
        folder: ref.folderId.isEmpty ? old.folder : ref.folderId,
        name: ref.name,
        fileModified: ref.modified,
        size: ref.size,
        deleted: false,
      );
      store.put(next);
      byNewPath[ref.path] = next;
      reassociated++;
    }

    // 跨设备同图认领：另一台设备同步来的记录在本机没有 path（path 是设备私有字段）。
    // 典型触发：手机相册自动备份到 PC 的相机胶卷目录，PC 端又把这个目录导入——
    // 两边各自扫描会各建一条 id 不同的记录，同步按 id 求并集，列表出现两条一模一样的
    // 收款单、合计翻倍。这里把「本机新出现的图」与「path 为空、文件名与字节数完全一致」
    // 的远端记录配对，直接把 path 补上（等价于认领），保留同步来的金额/备注。
    var claimed = 0;
    if (remoteOnly.isNotEmpty) {
      final rest = fresh.where((r) => !byNewPath.containsKey(r.path)).toList();
      final byKeyOld = <String, List<Bill>>{};
      for (final b in remoteOnly) {
        byKeyOld.putIfAbsent(_dupKey(b.name, b.size), () => []).add(b);
      }
      final byKeyNew = <String, List<PhotoRef>>{};
      for (final r in rest) {
        if (r.size <= 0) continue;
        byKeyNew.putIfAbsent(_dupKey(r.name, r.size), () => []).add(r);
      }
      for (final entry in byKeyOld.entries) {
        final news = byKeyNew[entry.key];
        if (entry.value.length != 1 || news == null || news.length != 1) {
          continue;
        }
        final old = entry.value.single;
        final ref = news.single;
        final next = old.copyWith(
          path: ref.path,
          folder: ref.folderId.isEmpty ? old.folder : ref.folderId,
          name: ref.name,
          fileModified: ref.modified,
          size: ref.size,
        );
        store.put(next);
        byNewPath[ref.path] = next;
        claimed++;
      }
    }

    // 跨设备同图**合并**：「两端各自先扫描、之后才配同步」时，同一张图在两边都已经
    // 是带 path 的记录。上面的认领只认「本机还没有记录的图」（`fresh`），这种顺序下
    // 永远不命中，两条 id 不同的记录就一直并存 —— 列表两行、合计静默翻倍。
    //
    // 判重只用 `(文件名小写, 字节数)`：
    //  * 这是本工程唯一一个跨设备稳定的等价键：id / path / folder 是设备私有，
    //    thumb / photo 的文件名由 id 生成（两台设备算出来不同），SAF 的 mtime 还可能
    //    恒为 0；而这个键已经在本函数上面那段认领里被当作「同一张图」的判据。
    //  * 两边都必须**各自唯一**：一多就说明是「同名的另一张截图」，宁可漏合并。
    //  * 金额必须**两边都非空且相等**：一方还没识别时合并会把已有金额清空
    //    （mergeBill 是整条 LWW），金额不同时谁对谁错程序判断不了 —— 都不猜，
    //    只在扫描摘要里留「待人工确认重复」，等下一轮识别出来再合并。
    //
    // 幸存者的 id 必须由**两台设备算出来同一个**（按 id 字典序）：否则两台设备各把
    // 对方那条打成墓碑，下一次同步两条都变成删除 —— 会直接少一笔账。
    var merged = 0;
    if (remoteOnly.isNotEmpty) {
      final settled = {for (final b in byNewPath.values) b.id};
      final byKeyLocal = <String, List<Bill>>{};
      for (final b in store.allIncludingDeleted) {
        if (b.deleted || b.path.isEmpty || b.size <= 0) continue;
        if (settled.contains(b.id)) continue;
        // 文件这次没列出来（目录列失败 / 被移走）：交给收尾清理判墓碑，不能当成
        // 「本机这一份还在」去合并，否则会把另一台设备的账并到一条要删的记录上。
        if (!alive.contains(b.path)) continue;
        byKeyLocal.putIfAbsent(_dupKey(b.name, b.size), () => []).add(b);
      }
      final byKeyRemote = <String, List<Bill>>{};
      for (final b in remoteOnly) {
        if (settled.contains(b.id)) continue;
        byKeyRemote.putIfAbsent(_dupKey(b.name, b.size), () => []).add(b);
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final entry in byKeyRemote.entries) {
        final locals = byKeyLocal[entry.key];
        if (entry.value.length != 1 || locals == null || locals.length != 1) {
          continue;
        }
        final r = entry.value.single;
        final l = locals.single;
        // 只合并「两边都已识别出金额、且金额一致」的记录。
        //
        // 一方金额为空（还没识别 / 刚被撤回）时**不合并**：[mergeBill] 是整条 LWW，
        // `folded` 可能是金额为空的那条，合并会把本机已经识别、甚至手工确认过的金额
        // 一起清成「未识别」——那正是这条修复要防的「静默错账」。留到下一轮：
        // 两边都识别出来再合并，本轮只把它记成「待人工确认重复」。
        //
        // 金额不同的两条里一定有一条是错的，程序分不出谁对谁错，同样不猜。
        final la = l.amountCents;
        final ra = r.amountCents;
        if (la == null || ra == null || la != ra) {
          pendingDuplicate++;
          if (pendingNames.length < 2) pendingNames.add(l.name);
          continue;
        }
        final folded = mergeBill(l, r);
        final keepLocal = l.id.compareTo(r.id) <= 0;
        final base = keepLocal ? l : r;
        final loser = keepLocal ? r : l;
        final survivor = base.copyWith(
          // 共享字段沿用现有 LWW 合并语义（[mergeBill]），不另立规则
          name: folded.name,
          amountCents: folded.amountCents,
          confidence: folded.confidence,
          // 一方手工确认过，合并后这条仍是手工的：否则下一轮扫描会把它当自动结果
          // 覆盖掉（README 承诺「重新扫描永远不会覆盖手工结果」）。
          manual: l.manual || r.manual,
          note: folded.note,
          importedAt: folded.importedAt,
          updatedAt: folded.updatedAt,
          // 缩略图 / 原图名字优先用**本机这条**的：`folded` 可能是另一端的记录，
          // 它的 `thumb` 指向本机还没下载的文件，照抄会让封面永久空白。
          thumb: l.thumb.isNotEmpty ? l.thumb : folded.thumb,
          photo: l.photo.isNotEmpty ? l.photo : folded.photo,
          // 本机文件属性永远用本机这条的：合并完这条记录仍代表这个文件
          path: l.path,
          folder: l.folder,
          size: l.size,
          fileModified: l.fileModified,
          deleted: false,
        );
        store.put(survivor);
        // 另一条打成墓碑并把 path 清空：同一个文件不能同时挂两条记录
        // （`byPath` 是按 path 建的索引，撞了就会有一条被静默忽略）。
        store.put(loser.copyWith(
          deleted: true,
          path: '',
          folder: '',
          updatedAt: now,
        ));
        // 主循环靠 byPath / byNewPath 认出「这个路径已经有记录」；不写回去就会
        // 给同一个文件再建第三条记录。
        byPath[l.path] = survivor;
        byNewPath[l.path] = survivor;
        merged++;
      }
    }

    return _ReassociateResult(
      reassociated: reassociated,
      claimed: claimed,
      merged: merged,
      mergedLocal: mergedLocal,
      pendingDuplicate: pendingDuplicate,
      pendingNames: pendingNames,
      byNewPath: byNewPath,
    );
  }

  /// 本机两个目录里各有一份同一张图时，把两条记录收敛成一条。
  ///
  /// 触发场景：相册和它的备份目录都被导入（手机自动备份到 PC 的相机胶卷目录、
  /// 或者用户把两个文件夹都授权进来）。同一个文件在两条路径下各算一条记录，
  /// 列表两行、合计翻倍——旧逻辑只处理「另一边没有 path」的跨设备重复
  /// （见上面那段跨设备合并），两条都有 path 的情况完全没管。
  ///
  /// 判据与跨设备合并**完全一致**（[_dupKey] 两边各自唯一、金额都非空且相等），
  /// 只多一条「两边都必须本轮真列到过」：文件已被移走的那条交给收尾清理判墓碑。
  ///
  /// 幸存者按 id 字典序选，两台设备各扫一次也收敛到同一条，本机文件属性
  /// （path/folder/size/fileModified/缩略图）永远跟着幸存者；被打掉的那条留墓碑，
  /// 但**保留它自己的 path**：清空 path 会让那份副本下次扫描时又被当成新图，
  /// 每轮都重建一条记录（等于白合并）。两条记录各自指向不同文件，按 path 建索引
  /// 不会撞；主循环看到「这个路径的记录是墓碑」就直接跳过。
  ({int merged, int pending}) _mergeLocalDuplicates(
    Map<String, Bill> byPath,
    Set<String> alive,
    void Function(String name) onPending,
  ) {
    final byKey = <String, List<Bill>>{};
    for (final b in store.allIncludingDeleted) {
      if (b.deleted || b.path.isEmpty || b.size <= 0) continue;
      // 这次没列出来（目录列失败 / 被移走）：交给收尾清理，别拿它去合并
      if (!alive.contains(b.path)) continue;
      byKey.putIfAbsent(_dupKey(b.name, b.size), () => []).add(b);
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    var merged = 0;
    var pending = 0;
    for (final entry in byKey.entries) {
      // 三份以上一多就说明是「同名的另一张截图」，宁可漏合并（同跨设备合并的取舍）
      if (entry.value.length != 2) continue;
      final a = entry.value[0];
      final b = entry.value[1];
      final aa = a.amountCents;
      final ba = b.amountCents;
      // 一方未识别 / 金额不同：谁对谁错程序判断不了，本轮只提示人工确认
      if (aa == null || ba == null || aa != ba) {
        pending++;
        onPending(a.name);
        continue;
      }
      final keepA = a.id.compareTo(b.id) <= 0;
      final keeper = keepA ? a : b;
      final loser = keepA ? b : a;
      // 共享字段沿用现有 LWW 语义（[mergeBill]），不另立规则
      final folded = mergeBill(a, b);
      final survivor = keeper.copyWith(
        name: folded.name,
        amountCents: folded.amountCents,
        confidence: folded.confidence,
        // 任一条手工确认过，合并后仍是手工的，否则下一轮扫描会覆盖它
        manual: a.manual || b.manual,
        note: folded.note,
        importedAt: folded.importedAt,
        updatedAt: folded.updatedAt,
        deleted: false,
      );
      store.put(survivor);
      final tombstone = loser.copyWith(deleted: true, updatedAt: now);
      store.put(tombstone);
      // 主循环靠 byPath 认出「这个路径已经有记录」：墓碑必须写回索引，否则
      // 那份副本会被当成新图再建一条记录，等于白合并（见方法注释）。
      byPath[loser.path] = tombstone;
      byPath[keeper.path] = survivor;
      merged++;
    }
    return (merged: merged, pending: pending);
  }

  /// 跨设备判重用的等价键：文件名（小写）+ 字节数。
  ///
  /// 两边都必须各自唯一才算「同一张图」，见 [_reassociate] 里的合并段。
  static String _dupKey(String name, int size) =>
      '${name.toLowerCase()}\u0000$size';

  /// 把「路径消失的旧记录」与「本次新出现的路径」按文件指纹做一对一配对。
  ///
  /// 按代价从严格到宽松三层：
  ///  1. 文件名 + 修改时间 + 字节数（同一张图被移到了别的目录）；
  ///  2. 扩展名 + 修改时间 + 字节数（只改名、没改扩展名：name 变了，第 1 层配不上）；
  ///  3. 文件名 + 修改时间（某一边拿不到字节数时；大小未知不等于「不一样」）。
  ///
  /// 每层都要求同指纹在两边**各只有一条**。宁可漏配（退化成以前的重建 + 墓碑，
  /// 至少不会错账），也不能把两张不同的图认成同一张——那会把金额/备注写到别的收款单上。
  List<(Bill, PhotoRef)> _matchMovedFiles(
    List<Bill> missing,
    List<PhotoRef> fresh,
  ) {
    if (missing.isEmpty || fresh.isEmpty) return const [];
    final matches = <(Bill, PhotoRef)>[];
    final matchedIds = <String>{};
    final matchedPaths = <String>{};

    void match(
      List<Bill> olds,
      List<PhotoRef> news,
      String Function(int modified, int size, String name) key,
    ) {
      final byKeyOld = <String, List<Bill>>{};
      for (final b in olds) {
        if (matchedIds.contains(b.id)) continue;
        byKeyOld
            .putIfAbsent(key(b.fileModified, b.size, b.name), () => [])
            .add(b);
      }
      final byKeyNew = <String, List<PhotoRef>>{};
      for (final r in news) {
        if (matchedPaths.contains(r.path)) continue;
        byKeyNew.putIfAbsent(key(r.modified, r.size, r.name), () => []).add(r);
      }
      for (final entry in byKeyOld.entries) {
        final newOnes = byKeyNew[entry.key];
        if (entry.value.length != 1 || newOnes == null || newOnes.length != 1) {
          continue;
        }
        matchedIds.add(entry.value.single.id);
        matchedPaths.add(newOnes.single.path);
        matches.add((entry.value.single, newOnes.single));
      }
    }

    // 指纹一：文件名 + 修改时间 + 字节数。
    match(
      missing,
      fresh,
      (modified, size, name) =>
          '${name.toLowerCase()}\u0000$modified\u0000$size',
    );
    // 指纹二：扩展名 + 修改时间 + 字节数（改名）。要求时间和大小都已知（> 0），
    // 避开 SAF 拿不到时间时的 0/0 误配。
    match(
      missing.where((b) => b.fileModified > 0 && b.size > 0).toList(),
      fresh.where((r) => r.modified > 0 && r.size > 0).toList(),
      (modified, size, name) {
        final dot = name.lastIndexOf('.');
        final ext = dot >= 0 ? name.substring(dot).toLowerCase() : '';
        return '$ext\u0000$modified\u0000$size';
      },
    );
    // 指纹三：文件名 + 修改时间（拿不到字节数时）。
    match(
      missing.where((b) => b.size <= 0 && b.fileModified > 0).toList(),
      fresh.where((r) => r.size <= 0 && r.modified > 0).toList(),
      (modified, size, name) => '${name.toLowerCase()}\u0000$modified',
    );
    return matches;
  }

  /// 这条记录还是不是扫描开始时看到的那一份。
  ///
  /// 扫描一条一条跑、每条都要 await 解码与识别；这期间用户完全可能在列表里
  /// 手改金额或删掉它。写回前用 `updatedAt` 比对一次：对不上就整条让位，
  /// 绝不拿旧快照覆盖用户的选择。
  bool _stillOwned(Bill prev) {
    final cur = store.byId(prev.id);
    if (cur == null) return false;
    if (cur.deleted) return false;
    if (cur.updatedAt != prev.updatedAt) return false;
    if (cur.manual && !prev.manual) return false;
    return true;
  }

  Future<_Outcome> _recognize(PhotoRef ref, String billId) async {
    int? cents;
    var confidence = 0.0;
    // 「图都读不出来」和「读出来了但认不出金额」要分开报：
    // 前者要查来源（HEIC 解不了 / 权限被撤 / 大图 OOM），后者才是识别算法的事。
    var loadFailed = false;
    try {
      final ocr = await source.loadForOcr(ref.path);
      if (ocr == null) {
        loadFailed = true;
      } else {
        final r = AmountReader.read(ocr.rgba, ocr.width, ocr.height);
        confidence = r.confidence;
        // 认出来就记下来：置信度不够的由界面标「待核对」，不丢数据
        cents = Bill.centsFromYuan(r.value);
      }
    } catch (_) {
      // 单张失败不影响整批
      loadFailed = true;
    }

    final thumb = await _ensureThumb(ref, billId);
    return _Outcome(cents, confidence, thumb, loadFailed);
  }

  /// 缩略图文件名固定为 `<记录 id>.jpg` —— 同步（远端 thumbs/）与
  /// 本地清理（[BillStore.pruneThumbs]）都依赖这个约定，不能随意改。
  Future<String> _ensureThumb(PhotoRef ref, String billId) async {
    try {
      final bytes = await source.makeThumbBytes(ref.path);
      if (bytes == null || bytes.isEmpty) return '';
      await dirs.thumbDir.create(recursive: true);
      final name = '$billId.jpg';
      final f = File(p.join(dirs.thumbDir.path, name));
      if (!await f.exists() || (await f.length()) != bytes.length) {
        final tmp = File('${f.path}.tmp');
        await tmp.writeAsBytes(bytes, flush: true);
        await tmp.rename(f.path);
      }
      return name;
    } catch (_) {
      return '';
    }
  }
}

class _Outcome {
  const _Outcome(this.cents, this.confidence, this.thumb, this.loadFailed);
  final int? cents;
  final double confidence;
  final String thumb;

  /// 图片根本没读出来（不是「读出来了但没认金额」）。
  final bool loadFailed;
}

/// [Scanner._reassociate] 的结果：重新关联/认领/合并了多少条，以及 新路径 → 记录。
class _ReassociateResult {
  const _ReassociateResult({
    this.reassociated = 0,
    this.claimed = 0,
    this.merged = 0,
    this.mergedLocal = 0,
    this.pendingDuplicate = 0,
    this.pendingNames = const <String>[],
    this.byNewPath = const <String, Bill>{},
  });

  /// 同一个文件换路径后接回旧记录的数量。
  final int reassociated;

  /// 认领了其他设备同步来的记录的数量（避免跨设备同图重复）。
  final int claimed;

  /// 两端各自先扫描导致的同图重复记录：已合并掉的数量。
  final int merged;

  /// 本机两个目录里各有一份同一张图：已合并掉的数量（两条记录都有 path）。
  final int mergedLocal;

  /// 同名同大小、但金额不同所以**没有**自动合并的数量（待人工确认）。
  final int pendingDuplicate;

  /// 待人工确认的那几条的文件名（只取前两个，给摘要用）。
  final List<String> pendingNames;

  /// 新路径 → 应直接当作已有记录处理的 Bill。
  final Map<String, Bill> byNewPath;
}
