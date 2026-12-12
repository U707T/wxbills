import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../data/store.dart';
import '../model/bill.dart';
import '../platform/photo_source.dart';
import 'webdav_client.dart';

/// 同步进度（用于界面上的进度条与文案）。
class SyncProgress {
  const SyncProgress(this.step, this.done, this.total, {this.message = ''});

  final String step;
  final int done;
  final int total;
  final String message;

  double get fraction => total <= 0 ? 0 : (done / total).clamp(0.0, 1.0);
}

/// 同步结果。
class SyncResult {
  const SyncResult({
    required this.ok,
    this.message = '',
    this.pushed = 0,
    this.pulled = 0,
    this.thumbsUp = 0,
    this.thumbsDown = 0,
    this.photosUp = 0,
    this.photosDown = 0,
    this.photosSkipped = 0,
    this.conflicts = 0,
  });

  final bool ok;
  final String message;
  final int pushed;
  final int pulled;
  final int thumbsUp;
  final int thumbsDown;

  /// 原图（完整尺寸）的上传 / 下载张数。
  final int photosUp;
  final int photosDown;

  /// 因为文件太大或读不出来而没同步的原图张数。
  final int photosSkipped;

  /// 两台设备都改过、需要按时间裁决的条数。
  final int conflicts;

  static SyncResult failure(String message) =>
      SyncResult(ok: false, message: message);

  @override
  String toString() => message;
}

/// 一轮原图同步的结果（[remote]/[listed] 供收尾清理远端孤儿文件用）。
typedef _PhotoSync = ({
  int up,
  int down,
  int skipped,
  Map<String, DavEntry> remote,
  bool listed,
});

/// 一轮缩略图同步的结果。
typedef _ThumbSync = ({
  int up,
  int down,
  Map<String, DavEntry> remote,
  bool listed,
});

/// WebDAV 同步引擎。
///
/// ## 远端布局
/// ```
/// <配置的地址>/
///   bills.json          全部记录（含墓碑）的完整快照
///   thumbs/<id>.jpg     缩略图（随记录一起同步）
/// ```
///
/// ## 为什么是「整份快照 + 条件写」而不是「按文件增量」
/// 收款单条数在几百量级，整份 JSON 只有几十 KB，一次 PUT 就完成；
/// 用 ETag 做条件写（`If-Match`）保证并发安全：别人先写了就拿到 412，
/// 重新下载 → 重新合并 → 再写，不会互相覆盖。这比自造增量日志简单可靠得多。
///
/// ## 合并规则
/// 同一 id 先看删除：任一端删除即删除胜（见 [mergeBill]），避免「删了又回来」；
/// 都没删时取 `updatedAt` 更新的那条。删除是墓碑（`deleted=1`），所以
/// 「A 删、B 改」一定收敛到已删除，不会复活。
class SyncEngine {
  SyncEngine(this.store, {this.deviceName = '', PhotoSource? source})
    : _photoSource = source;

  final BillStore store;
  final String deviceName;

  /// 读本机原图用（Android 是 SAF，桌面是文件系统）。
  ///
  /// 为空表示这次同步不传原图（只下载）：测试里只关心记录合并时不必造一个
  /// 图片源；AppController 会把它传进来。
  final PhotoSource? _photoSource;

  static const String snapshotName = 'bills.json';
  static const String thumbsDirName = 'thumbs';
  static const String photosDirName = 'photos';

  /// 单张原图的上限。超过就跳过并在结果里说一声——
  /// 一张 100MB 的图会把整个同步卡死，也会把网盘配额吃光。
  static const int maxPhotoBytes = 32 << 20;

  static const int _maxAttempts = 3;

  /// 墓碑保留期：超过这个时间的删除记录，会随合并结果一起从远端快照里清掉。
  /// 代价说清楚：离线超过 120 天的设备再上线，会把这些记录当成「远端没有」
  /// 重新推回来——这是删除优先策略下无法避免的取舍。
  static const int tombstoneTtlMs = 120 * 24 * 3600 * 1000;

  /// 本轮文件同步因为「远端目录读不出来」而跳过的说明（空表示没跳过）。
  String _mediaWarning = '';

  WebDavClient _client() {
    final cfg = store.sync;
    return WebDavClient(
      cfg.url,
      username: cfg.username,
      password: cfg.password,
      allowInsecureTls: cfg.allowInsecureTls,
    );
  }

  /// 执行一次双向同步。
  ///
  /// [onProgress] 在同步线程里被调用，界面自行切回主线程。
  Future<SyncResult> run({void Function(SyncProgress)? onProgress}) async {
    final cfg = store.sync;
    if (!cfg.configured) return SyncResult.failure('还没有配置 WebDAV 服务器');

    final client = _client();
    _mediaWarning = '';
    try {
      onProgress?.call(const SyncProgress('连接服务器…', 0, 1));
      final snapshotUrl = '${client.root}/$snapshotName';
      final dirUrl = '${client.root}/';
      // 刻意不在这里 MKCOL：坚果云这类网盘上「允许写文件、但拒绝建目录」是真实存在的
      // 组合。直接写快照，只有父目录确实不存在（404/409）时才去建目录再重试。

      // ---------------------------------------------------------- 1. 下载 + 合并
      onProgress?.call(const SyncProgress('下载远端数据…', 0, 1));
      var attempt = 0;
      while (true) {
        attempt++;
        final remote = await client.get(snapshotUrl);
        final parsedRemote = _parseSnapshot(remote.bytes);
        final remoteBills = parsedRemote.bills;

        final localBefore = <String, Bill>{
          for (final b in store.allIncludingDeleted) b.id: b,
        };
        final merged = <String, Bill>{};

        final ids = <String>{...localBefore.keys, ...remoteBills.keys};
        for (final id in ids) {
          final l = localBefore[id];
          final r = remoteBills[id];
          if (l == null) {
            // 路径 / 文件夹是设备私有字段，远端副本对本机没有意义。
            // 清空而非照搬，避免远端快照诱导本机读取或复制任意文件。
            merged[id] = r!.copyWith(path: '', folder: '');
            continue;
          }
          if (r == null) {
            merged[id] = l;
            continue;
          }
          final winner = mergeBill(l, r);
          // path / folder 是本机定位，属于「设备私有」字段：
          // 远端记录里的路径在这台设备上没有意义，一律保留本机值。
          // size 同理（本机文件的字节数）：本地有记录时以本地为准，只在本机没有记录时
          // 才沿用远端值（认领跨设备同图时要用它比对）。
          // photo 是跨设备共享的（`<id>.<ext>`，谁先传都算数），
          // 只要任一端有名字就留着，别因为这条记录"旧"而把原图弄丢。
          final photo = winner.photo.isNotEmpty
              ? winner.photo
              : (l.photo.isNotEmpty ? l.photo : r.photo);
          merged[id] = winner.copyWith(
            path: l.path,
            folder: l.folder,
            size: l.size > 0 ? l.size : winner.size,
            photo: photo,
          );
        }

        // 过期墓碑：必须从**合并结果**里清，而不是只清本机。
        // 只清本机的话下一次同步会把远端那份原样合并回来，清理永远不生效。
        final tombstoneCutoff =
            DateTime.now().millisecondsSinceEpoch - tombstoneTtlMs;
        final expired = merged.values
            .where((b) => b.deleted && b.updatedAt < tombstoneCutoff)
            .map((b) => b.id)
            .toSet();
        if (expired.isNotEmpty) {
          merged.removeWhere((id, _) => expired.contains(id));
        }

        // 本机被远端改动的条数（界面上的「拉取」）
        final pulled = merged.values.where((b) {
          final before = localBefore[b.id];
          return before == null || !_sameContent(before, b);
        }).length;

        // 双方都改过、靠 updatedAt 裁决的条数（诊断用）
        final conflicts = merged.values.where((b) {
          final l = localBefore[b.id];
          final r = remoteBills[b.id];
          return l != null &&
              r != null &&
              l.updatedAt != r.updatedAt &&
              !_sameContent(l, r) &&
              _sameContent(b, l);
        }).length;

        final changedLocal = merged.values.where((b) {
          final before = localBefore[b.id];
          return before == null || !_sameContent(before, b);
        }).toList();

        store.putAll(changedLocal);
        // 过期墓碑从本机也去掉（merged 里已经不再包含它们）。
        store.dropBills(expired);
        await store.save();

        // ---------------------------------------------------------- 2. 原图
        // 先传/拉原图，再写快照：快照里的 `photo` 名字必须已经对应到远端的
        // 真实文件，否则另一台设备会照着名字去下载一个还不存在的东西。
        final photos = await _syncPhotos(client, onProgress);

        // ---------------------------------------------------------- 3. 缩略图
        // 缩略图也要排在快照上传**之前**：快照一旦写上去，另一台设备立刻会照着
        // `thumb` 名字来下载；此时远端还没有文件就只能显示占位图，要等下一轮补。
        final thumbStats = await _syncThumbs(
          client,
          remoteBills,
          onProgress,
        );

        // ---------------------------------------------------------- 4. 上传合并结果
        onProgress?.call(SyncProgress('上传合并结果…', 0, 1));
        // 用落盘后的**最新**记录编码：上面那步可能刚给若干条补上了 `photo`。
        final latest = store.allIncludingDeleted;
        // 远端需要被本机改写的条数（界面上的「上传」）
        final toPush = latest.where((b) {
          final r = remoteBills[b.id];
          return r == null || !_sameContent(b, r);
        }).length;
        final payload = _encodeSnapshot(latest);
        // 只在「合并结果和远端内容不一致」时才写回：
        //  * 不能用「字节是否相同」判断 —— 快照里带 savedAt 时间戳，字节永远不同；
        //  * 也不能只看「本机是否变化」—— 本机已是最终版本时（例如刚被远端合并过）
        //    同样需要把结果推上去，否则这台设备的修改永远传不出去。
        // 远端还留着已被清掉的墓碑时也要写一次，否则远端快照永远瘦不下来。
        final purgedOnRemote = expired
            .where((id) => remoteBills.containsKey(id))
            .length;
        final needWrite =
            remote.bytes == null ||
            toPush > 0 ||
            purgedOnRemote > 0 ||
            parsedRemote.hasDevicePaths;

        var pushed = 0;
        if (needWrite) {
          try {
            try {
              try {
                await client.put(
                  snapshotUrl,
                  payload,
                  ifMatch: remote.etag,
                  createOnly: remote.bytes == null,
                );
              } on PreconditionFailedException {
                rethrow;
              } on WebDavException catch (e) {
                if (remote.bytes == null &&
                    (e.status == 400 || e.status == 405 || e.status == 501)) {
                  throw WebDavException(
                    '${e.message}\n'
                    '为避免覆盖其他设备的数据，未进行无条件重试；'
                    '请使用支持 If-None-Match 条件创建的 WebDAV 服务。',
                  );
                }
                if (e.status != 404 && e.status != 409) rethrow;
                // 父目录不存在：建一次再重试（建不出来就是下面的提示）
                await client.ensureDir(dirUrl);
                try {
                  await client.put(
                    snapshotUrl,
                    payload,
                    ifMatch: remote.etag,
                    createOnly: remote.bytes == null,
                  );
                } on WebDavException catch (retryError) {
                  if (remote.bytes == null &&
                      (retryError.status == 400 ||
                          retryError.status == 404 ||
                          retryError.status == 405 ||
                          retryError.status == 501)) {
                    throw WebDavException(
                      '${_uploadHint(retryError, client.root)}\n'
                      '为避免覆盖其他设备的数据，未进行无条件重试；'
                      '如果这个目录可写，服务器可能不支持安全的 If-None-Match 条件创建。',
                    );
                  }
                  rethrow;
                }
              }
            } on WebDavException catch (e) {
              if (e is PreconditionFailedException) rethrow;
              // 写不进去这类问题，把具体怎么改直接写进结果
              throw WebDavException(_uploadHint(e, client.root), e, e.status);
            }
            pushed = toPush;
          } on PreconditionFailedException {
            // 别人刚写过：重新下载 → 重新合并（最多 3 轮）
            if (attempt >= _maxAttempts) {
              // 这条早退路径也必须落 `lastSyncOk=false`：界面上的「同步失败说明卡」
              // 只看这个状态（见 AppController.syncFailed），漏记就会出现
              // 「上次明明失败了，点同步却直接重试、看不到任何原因」。
              return await _fail('同步冲突：其他设备一直在修改，请稍后重试');
            }
            continue;
          }
        }

        // ---------------------------------------------------------- 5. 远端孤儿文件
        // photos/、thumbs/ 只增不减最终会把网盘配额吃光：记录删掉后快照不再引用
        // 文件，远端文件却永远留着。这里在本轮成功写回快照之后，用「成功列出的远端
        // 清单 − 仍被引用的文件名」做差集清理（有年龄保护，见 [_pruneRemoteOrphans]）。
        final orphansRemoved = await _pruneRemoteOrphans(
          client,
          photos: photos.remote,
          photosListed: photos.listed,
          thumbs: thumbStats.remote,
          thumbsListed: thumbStats.listed,
        );

        final now = DateTime.now().millisecondsSinceEpoch;
        final summary = _summary(
          pushed,
          pulled,
          thumbStats.up,
          thumbStats.down,
          thumbsDirFlat: thumbsAreFlat,
          photosUp: photos.up,
          photosDown: photos.down,
          photosSkipped: photos.skipped,
          photosDirFlat: photosAreFlat,
          orphansRemoved: orphansRemoved,
          warning: _mediaWarning,
          etagUnsafe:
              remote.bytes != null &&
              WebDavClient.strongEtag(remote.etag).isEmpty,
        );
        store.recordSync(now, summary, ok: true);
        await store.save();
        // 删掉的记录（墓碑）不该继续占着缩略图/原图副本。以前只在扫描末尾清，
        // 而扫描默认不会自动跑——这里顺手清一次，删完同步就释放空间。
        await store.pruneThumbs();
        await store.pruneMedia();
        onProgress?.call(SyncProgress('完成', 1, 1, message: summary));
        return SyncResult(
          ok: true,
          message: summary,
          pushed: pushed,
          pulled: pulled,
          thumbsUp: thumbStats.up,
          thumbsDown: thumbStats.down,
          photosUp: photos.up,
          photosDown: photos.down,
          photosSkipped: photos.skipped,
          conflicts: conflicts,
        );
      }
    } on WebDavException catch (e) {
      return _fail(e.message);
    } catch (e) {
      return _fail('同步失败：$e');
    } finally {
      client.close();
    }
  }

  /// 统一记录一次同步失败并返回失败结果。
  ///
  /// 所有 `SyncResult.failure` 出口都要经过这里：`lastSyncOk` 是界面判断
  /// 「要不要弹失败说明卡」的唯一依据（见 `AppController.syncFailed` 与
  /// `BillsPage._onSyncPressed`）。早退路径只 `return SyncResult.failure(...)`
  /// 而不写 `recordSync`，就会保持上一次的成功状态，卡片永远不出现。
  Future<SyncResult> _fail(String message) async {
    final text = message.startsWith('同步失败') ? message : '同步失败：$message';
    store.recordSync(DateTime.now().millisecondsSinceEpoch, text, ok: false);
    await store.save();
    return SyncResult.failure(message);
  }

  /// 测试连接 = **验证路径真的可用**：能读目录，不存在就建出来再读一次。
  ///
  /// 只做一次 PROPFIND 的话，坚果云上填了一个还没创建的目录会直接报 404，
  /// 用户会以为地址错了。这里把「不存在」当成待创建，创建后再确认可读，
  /// 并把最终绝对路径回显出来——路径到底通不通，一眼能看到。
  Future<String> testConnection() async {
    final client = _client();
    final dirUrl = '${client.root}/';
    try {
      List<DavEntry>? entries;
      try {
        entries = await client.list(dirUrl);
      } on WebDavException catch (e) {
        if (e.status != 404) rethrow;
        await client.ensureDir(dirUrl);
        entries = await client.list(dirUrl);
      }
      // 2) 写权限：写一个探针文件再删掉。
      //    坚果云的 WebDAV 根目录能读不能写；不测这一步的话，用户会先看到
      //    「路径可用」，然后同步时才炸在 404 上。
      final probeUrl = '${client.root}/.wxbills-write-test-${newId()}';
      var conditionalCreateWarning = '';
      try {
        await client.put(
          probeUrl,
          utf8.encode('ok'),
          createOnly: true,
          contentType: 'text/plain',
        );
      } on WebDavException catch (e) {
        if (e.status != 400 &&
            e.status != 404 &&
            e.status != 405 &&
            e.status != 501) {
          return _friendlyError(e, client.root, writing: true);
        }
        // 仅对随机探针文件退回普通 PUT，以区分目录不可写和服务器不支持条件请求。
        // 账单快照始终保持 fail-closed，绝不会在缺少并发保护时裸写。
        try {
          await client.put(
            probeUrl,
            utf8.encode('ok'),
            contentType: 'text/plain',
          );
        } on WebDavException catch (writeError) {
          return _friendlyError(writeError, client.root, writing: true);
        }
        conditionalCreateWarning = '（服务器不支持安全的条件创建；同步会中止以避免覆盖其他设备数据）';
      }
      var probeCleanupWarning = '';
      try {
        await client.delete(probeUrl);
      } on WebDavException {
        probeCleanupWarning = '（测试探针未能删除，服务器可能不支持 DELETE）';
      }

      final files = entries.where((e) => !e.isDirectory).toList();
      final hasSnapshot = files.any((e) => e.name == snapshotName);
      final where = '路径：${client.root}/';
      return hasSnapshot
          ? '连接成功，路径可读可写。$where（已有远端快照，共 ${files.length} 个文件）$conditionalCreateWarning$probeCleanupWarning'
          : '连接成功，路径可读可写。$where（远端为空，首次同步会上传本机数据）$conditionalCreateWarning$probeCleanupWarning';
    } on WebDavException catch (e) {
      return _friendlyError(e, client.root);
    } finally {
      client.close();
    }
  }

  /// 上传 404 时给出能照做的建议。
  ///
  /// 坚果云的 WebDAV 根目录（`https://dav.jianguoyun.com/dav/`）**只读**：
  /// PROPFIND 正常、PUT 却回 404 ObjectNotFound。文件必须写在子目录里。
  static String _uploadHint(WebDavException e, String root) {
    final base = root.replaceAll(RegExp(r'/+$'), '');
    if (e.status == 404 || e.status == 409) {
      return '上传失败：服务端说这个位置不存在（HTTP ${e.status} ObjectNotFound），'
          '而且自动建目录也没成功。这通常是网盘对 WebDAV 的**写入**有限制：\n'
          '① 先在坚果云 App / 网页里手动新建一个文件夹（例如 wxbills）；\n'
          '② 把服务器地址填成 $base/wxbills ；\n'
          '③ 再点「测试连接」——它会真的写一个探针文件来验证能不能写。';
    }
    if (e.status == 403) {
      return '上传失败：这个账号在 $base 上没有写入权限（HTTP 403）。'
          '坚果云请确认用的是「应用密码」，且没有开启只读限制。';
    }
    if (e.status == 507 || e.status == 429) {
      return '上传失败：网盘空间不足或触发了限流（HTTP ${e.status}）。';
    }
    return e.message;
  }

  /// 把状态码翻译成用户能照着做的提示（坚果云是最常见的配置场景）。
  static String _friendlyError(
    WebDavException e,
    String root, {
    bool writing = false,
  }) {
    if (writing) return _uploadHint(e, root);
    switch (e.status) {
      case 401:
        return '连接失败：账号或密码不对。坚果云要在「账户信息 → 安全选项 → 添加应用密码」'
            '生成一个专用密码，填到「密码」里——直接用登录密码会一直 401。';
      case 403:
        return '连接失败：这个账号没有写入 $root 的权限（HTTP 403）。';
      case 404:
        return '连接失败：路径不存在且创建失败（HTTP 404）：$root';
      case 409:
        return '连接失败：上级目录不存在（HTTP 409）。检查地址里的层级，'
            '坚果云的 WebDAV 根是 https://dav.jianguoyun.com/dav/';
      case 507:
        return '连接失败：网盘空间不足（HTTP 507）。';
      default:
        return '连接失败：${e.message}';
    }
  }

  // ---------------------------------------------------------------- 原图

  /// 这个网盘不允许建子目录时（坚果云就是这样）：原图退化到与快照同目录，
  /// 文件名加 `photo_` 前缀。每轮同步重新判断一次，不落盘。
  bool photosAreFlat = false;

  static const String _flatPhotoPrefix = 'photo_';

  /// 上传 / 下载原图，返回（上传数, 下载数, 跳过数）+ 本轮远端目录清单。
  ///
  /// 为什么要传原图：缩略图只有 256px，粘到聊天窗口里是糊的，也没法拿去重新识别；
  /// 而记录里的 `path` 是**设备私有**的（Android 是 content://，桌面是另一台机器
  /// 的路径），跨设备没有意义。所以原图必须单独传一份，另一台设备下回来才算真同步。
  ///
  /// [remote] / [listed] 供同步收尾清理远端孤儿文件用：只有本轮真的列成功过，
  /// 才敢把「清单里没有」之外的文件当孤儿删掉。
  Future<_PhotoSync> _syncPhotos(
    WebDavClient client,
    void Function(SyncProgress)? onProgress,
  ) async {
    final bills = store.liveBills;
    final base = '${client.root}/$photosDirName';
    final remote = <String, DavEntry>{};
    var flat = false;
    var listed = false;
    try {
      for (final e in await client.list('$base/')) {
        if (!e.isDirectory) remote[e.name] = e;
      }
      listed = true;
    } on WebDavException catch (e) {
      if (e.status != 404) {
        // 关键：不能把「列不出来」当成「远端是空的」——那会让每条记录都判定成
        // 「远端没有 → 需要上传」，几百 MB 原图白传一遍，还可能全部写失败。
        _mediaWarning =
            '远端 $photosDirName 目录读取失败（${e.status ?? '网络错误'}），本轮跳过原图同步';
        return (
          up: 0,
          down: 0,
          skipped: 0,
          remote: remote,
          listed: false,
        );
      }
      if (bills.isEmpty) {
        // 目录还不存在、也没有要同步的原图：不建空目录，也没有孤儿可清。
        return (up: 0, down: 0, skipped: 0, remote: remote, listed: true);
      }
      // 目录还不存在：建一次；建不出来就退化（和缩略图同一套兜底）。
      var created = true;
      try {
        await client.ensureDir(base);
      } on WebDavException {
        created = false;
      }
      if (!created) {
        flat = true;
        photosAreFlat = true;
        try {
          for (final e in await client.list('${client.root}/')) {
            if (e.isDirectory) continue;
            if (e.name.startsWith(_flatPhotoPrefix)) {
              remote[e.name.substring(_flatPhotoPrefix.length)] = e;
            }
          }
          listed = true;
        } on WebDavException {
          _mediaWarning = '远端目录列不出来，本轮跳过原图同步';
          return (
            up: 0,
            down: 0,
            skipped: 0,
            remote: remote,
            listed: false,
          );
        }
      } else {
        listed = true;
      }
    }

    var up = 0;
    var down = 0;
    var skipped = 0;
    for (var i = 0; i < bills.length; i++) {
      final b = bills[i];
      onProgress?.call(SyncProgress('同步原图…', i + 1, bills.length));

      // 名字由 id + 扩展名决定：两台设备各算各的，结果一定是同一个。
      final name = b.photo.isNotEmpty ? b.photo : photoNameFor(b);
      final remoteEntry = remote[name];
      final localLength = await store.mediaLength(name);

      if (remoteEntry != null) {
        // 远端已有：把名字补进记录（另一台设备先传过、或老记录首次同步），
        // 本机没有副本就下载一份——复制时拿到的就是**原图**而不是缩略图。
        if (b.photo != name) _markPhoto(b.id, name);
        // 本机已经有这张原图、只是它不在 `media/` 里（就是记录自己的 `path`）：
        // 那一份正是**本机上传上去的**，不必再下载一份放 media/。以前只查 media/，
        // 于是上传原图的设备下一轮会把自己传的原图下回来，而 pruneMedia 以
        // 「记录引用了 photo」为保留清单 → 副本永不回收，每台设备常驻两份原图
        // （几百张时是几百 MB），汇总里还白报「下载原图 N 张」。
        //
        // 历史版本已经下过的那份副本也在这里一并删掉（记录的本机原图不在时，
        // 下一轮 `_hasLocalOriginal` 为 false，会走正常下载路径自愈）。
        if (await _hasLocalOriginal(b, remoteEntry.size)) {
          await store.deleteMedia(name);
          continue;
        }
        if (localLength != null) continue;
        try {
          final got = await client.get(remoteEntry.url, limit: maxPhotoBytes);
          final bytes = got.bytes;
          if (bytes != null && bytes.isNotEmpty) {
            await store.writeMedia(name, bytes);
            down++;
          }
        } on WebDavException {
          // 单张失败不影响整体，下次同步再补
        }
        continue;
      }

      // 远端还没有：把本机原图传上去。
      //
      // 先问大小再读字节：超过上限的图正好是「最需要拦住的」，现在这个顺序
      // 会先把几十 MB 读进堆再拒绝，Android 上就是 OOM。
      final knownLength = b.path.isEmpty
          ? null
          : await _photoSource?.originalLength(b.path);
      if (knownLength != null && knownLength > maxPhotoBytes) {
        skipped++;
        continue;
      }
      final bytes = await _readOriginalForUpload(b, name);
      if (bytes == null || bytes.isEmpty) continue;
      if (bytes.length > maxPhotoBytes) {
        skipped++;
        continue;
      }
      final target = flat
          ? '${client.root}/$_flatPhotoPrefix${WebDavClient.encodeSegment(name)}'
          : '$base/${WebDavClient.encodeSegment(name)}';
      try {
        await client.put(target, bytes, contentType: _contentTypeOf(name));
        up++;
        if (b.photo != name) _markPhoto(b.id, name);
      } on WebDavException {
        // 单张失败不影响整体
      }
    }
    return (
      up: up,
      down: down,
      skipped: skipped,
      remote: remote,
      listed: listed,
    );
  }

  /// 给记录补上原图文件名。
  ///
  /// 必须按 id 重读当前记录再改：`_syncPhotos` 开头拍的 `liveBills` 快照可能已经
  /// 过期（首轮同步要传几百 MB，几分钟里用户完全可能删掉或改掉某条记录）。
  /// 用旧对象 `copyWith` 写回会把墓碑/手工金额一起覆盖掉。
  void _markPhoto(String id, String name) {
    final cur = store.byId(id);
    // 已被删除的记录不要再动它：墓碑只需要同步删除，不需要原图文件名。
    if (cur == null || cur.deleted || cur.photo == name) return;
    store.put(cur.copyWith(photo: name));
  }

  /// 本机是否已经有这张原图（记录自己的 `path`，不是 `media/` 里那份同步副本）。
  ///
  /// 判据只有字节数：远端 `photos/<id>.<ext>` 就是这条记录的原图，`path` 也是这条
  /// 记录自己的本机原图，两者是同一张图；大小一致就足够判「不必再下载」。
  /// 拿不到大小（平台不支持 / 远端没给 Content-Length / 记录没有 path）时返回 false，
  /// 行为与以前完全一致——宁可多下一份，也不要让另一台设备缺图。
  Future<bool> _hasLocalOriginal(Bill b, int remoteSize) async {
    if (b.path.isEmpty || remoteSize <= 0) return false;
    final source = _photoSource;
    if (source == null) return false;
    try {
      final len = await source.originalLength(b.path);
      return len != null && len == remoteSize;
    } catch (_) {
      return false;
    }
  }

  /// 上传用的字节：先用记录里的本机原图（Android 走 SAF / 桌面走文件系统），
  /// 读不到再退到之前下载下来的副本（远端文件被误删时还能补回去）。
  Future<Uint8List?> _readOriginalForUpload(Bill b, String name) async {
    final source = _photoSource;
    if (source != null && b.path.isNotEmpty) {
      try {
        final bytes = await source.readOriginal(b.path);
        if (bytes != null && bytes.isNotEmpty) return bytes;
      } catch (_) {
        // 退回本地副本
      }
    }
    return store.readMedia(name);
  }

  /// 原图在远端的文件名：`<id><ext>`。
  ///
  /// 扩展名取记录里的原图名（同步来的记录也带着它），认不出就按 .jpg 存。
  static String photoNameFor(Bill b) {
    final dot = b.name.lastIndexOf('.');
    var ext = dot > 0 ? b.name.substring(dot).toLowerCase() : '';
    if (!RegExp(r'^\.[a-z0-9]{1,5}$').hasMatch(ext)) ext = '.jpg';
    return '${b.id}$ext';
  }

  static String _contentTypeOf(String name) {
    final n = name.toLowerCase();
    if (n.endsWith('.png')) return 'image/png';
    if (n.endsWith('.webp')) return 'image/webp';
    if (n.endsWith('.gif')) return 'image/gif';
    if (n.endsWith('.bmp')) return 'image/bmp';
    if (n.endsWith('.heic')) return 'image/heic';
    if (n.endsWith('.heif')) return 'image/heif';
    if (n.endsWith('.avif')) return 'image/avif';
    return 'image/jpeg';
  }

  // ---------------------------------------------------------------- 缩略图

  /// 这个网盘不允许建子目录（坚果云就是这样）：缩略图退化到与快照同目录，
  /// 文件名加 `thumb_` 前缀。每轮同步重新判断一次，不落盘。
  bool thumbsAreFlat = false;

  /// 退化模式下的文件名前缀。
  static const String _flatPrefix = 'thumb_';

  /// 同步缩略图，返回（上传数, 下载数）+ 本轮远端目录清单。
  ///
  /// 冲突方向（远端有 + 本地也有 + 长度不同）按**记录更新时间**裁决：
  ///  * 本机记录比远端新（刚重扫/重识别过）→ 上传本地缩略图，否则远端旧图会把
  ///    新图盖掉，而且覆盖后长度一致、`_ensureThumb` 不会再重建，列表长期显示旧图；
  ///  * 否则以远端为准下载：缩略图是原图的派生物，两端生成器不同（Android 系统
  ///    缩略图 / Windows image 包 q82）长度天然不等，一律上传会让两台机器每轮
  ///    互相覆盖，永远收敛不了。
  Future<_ThumbSync> _syncThumbs(
    WebDavClient client,
    Map<String, Bill> remoteBills,
    void Function(SyncProgress)? onProgress,
  ) async {
    final withThumb = store.liveBills.where((b) => b.thumb.isNotEmpty).toList();
    final base = '${client.root}/$thumbsDirName';
    final remote = <String, DavEntry>{};
    var flat = false;
    var listed = false;
    try {
      for (final e in await client.list('$base/')) {
        if (!e.isDirectory) remote[e.name] = e;
      }
      listed = true;
    } on WebDavException catch (e) {
      if (e.status != 404) {
        _mediaWarning =
            '远端 $thumbsDirName 目录读取失败'
            '（${e.status ?? '网络错误'}），本轮跳过缩略图同步';
        return (up: 0, down: 0, remote: remote, listed: false);
      }
      if (withThumb.isEmpty) {
        // 目录不存在、也没有缩略图要同步：不建空目录，也没有孤儿可清。
        return (up: 0, down: 0, remote: remote, listed: true);
      }
      // 目录还不存在：建一次。建不出来就退化——有些网盘（坚果云）
      // 允许直接写文件，但 MKCOL 被拒；此时把缩略图放到快照同目录，
      // 文件名加 thumb_ 前缀，功能不受影响。
      var created = true;
      try {
        await client.ensureDir(base);
      } on WebDavException {
        created = false;
      }
      if (!created) {
        flat = true;
        thumbsAreFlat = true;
        try {
          for (final e in await client.list('${client.root}/')) {
            if (e.isDirectory) continue;
            if (e.name.startsWith(_flatPrefix)) {
              remote[e.name.substring(_flatPrefix.length)] = e;
            }
          }
          listed = true;
        } on WebDavException {
          _mediaWarning = '远端目录列不出来，本轮跳过缩略图同步';
          return (up: 0, down: 0, remote: remote, listed: false);
        }
      } else {
        listed = true;
      }
    }

    var up = 0;
    var down = 0;
    for (var i = 0; i < withThumb.length; i++) {
      final b = withThumb[i];
      onProgress?.call(SyncProgress('同步缩略图…', i + 1, withThumb.length));
      final remoteEntry = remote[b.thumb];
      // 先只取本地文件长度：内容没变时不必把几百张缩略图读进内存
      final localLength = await store.thumbLength(b.thumb);
      if (localLength == null) {
        if (remoteEntry == null) continue;
        // 本机没有（例如刚从另一台设备同步来的记录）：下载下来才能显示。
        // 本地已经有了就不会再下载——重复同步不该重复拉同一张图。
        try {
          final got = await client.get(remoteEntry.url);
          final bytes = got.bytes;
          if (bytes != null && bytes.isNotEmpty) {
            await store.writeThumb(b.thumb, bytes);
            down++;
          }
        } on WebDavException {
          // 单张失败不影响整体
        }
      } else if (remoteEntry == null) {
        // 远端没有 → 补传（两端长度不可能一致，只能上传）。
        final local = await store.readThumb(b.thumb);
        if (local == null) continue;
        final target = flat
            ? '${client.root}/$_flatPrefix${WebDavClient.encodeSegment(b.thumb)}'
            : '$base/${WebDavClient.encodeSegment(b.thumb)}';
        try {
          await client.put(target, local, contentType: 'image/jpeg');
          up++;
        } on WebDavException {
          // 忽略单张失败
        }
      } else if (remoteEntry.size >= 0 && remoteEntry.size != localLength) {
        // 两边长度不同：谁新听谁的（见函数注释）。
        // 远端快照里没有这条记录（远端文件是上一轮上传中断留下的孤儿）时，
        // 本机记录才是唯一权威版本：上传本机缩略图，别拿孤儿文件盖掉它。
        final remoteBill = remoteBills[b.id];
        final localNewer =
            remoteBill == null || b.updatedAt > remoteBill.updatedAt;
        if (localNewer) {
          final local = await store.readThumb(b.thumb);
          if (local == null) continue;
          final target = flat
              ? '${client.root}/$_flatPrefix${WebDavClient.encodeSegment(b.thumb)}'
              : '$base/${WebDavClient.encodeSegment(b.thumb)}';
          try {
            await client.put(target, local, contentType: 'image/jpeg');
            up++;
          } on WebDavException {
            // 忽略单张失败
          }
          continue;
        }
        try {
          final got = await client.get(remoteEntry.url);
          final bytes = got.bytes;
          if (bytes != null && bytes.isNotEmpty) {
            await store.writeThumb(b.thumb, bytes);
            down++;
          }
        } on WebDavException {
          // 单张失败不影响整体
        }
      }
    }
    return (up: up, down: down, remote: remote, listed: listed);
  }

  // ---------------------------------------------------------------- 远端孤儿

  /// 本轮最多删几个远端孤儿文件（慢变量清理，不追求一轮清空）。
  static const int maxOrphansPerRound = 20;

  /// 孤儿文件至少「这么老」才删。
  ///
  /// 另一台设备可能刚上传完文件、快照还没写上来，此时在本机看它就是个「没人引用
  /// 的文件」；立刻删会把它的新原图/缩略图误删。服务器不给修改时间时一律不删。
  static const int orphanMinAgeMs = 24 * 3600 * 1000;

  /// 清理远端 `photos/`、`thumbs/` 里已经没有任何记录引用的文件。
  ///
  /// 删除记录（或改名重建、跨设备重复后删掉的那条）只会让快照不再引用文件，
  /// 远端文件此前从不删除，会慢慢吃掉网盘配额。这里做差集清理，三条安全前提
  /// 缺一不删：
  ///  1. 对应目录本轮**列举成功**（列不出来时不能把「没看到」当成「都是孤儿」）；
  ///  2. 文件够老（[orphanMinAgeMs]），服务器没给修改时间就不删；
  ///  3. 每轮总量上限 [maxOrphansPerRound]，单张失败静默，下一轮重试。
  Future<int> _pruneRemoteOrphans(
    WebDavClient client, {
    required Map<String, DavEntry> photos,
    required bool photosListed,
    required Map<String, DavEntry> thumbs,
    required bool thumbsListed,
  }) async {
    final live = store.liveBills;
    // 引用集合与上传时算文件名的方式保持一致：
    //  * 原图：优先记录里的 photo；还没回写 photo 的按 id+扩展名推导，
    //    否则「刚上传成功但记录还没补名字」的文件会被当成孤儿删掉；
    //  * 缩略图：记录里的 thumb。
    final keepPhotos = <String>{
      for (final b in live)
        if (b.photo.isNotEmpty) b.photo else photoNameFor(b),
    };
    final keepThumbs = <String>{
      for (final b in live)
        if (b.thumb.isNotEmpty) b.thumb,
    };
    final cutoff = DateTime.now().millisecondsSinceEpoch - orphanMinAgeMs;
    var removed = 0;

    Future<void> sweep(
      Map<String, DavEntry> remote,
      Set<String> keep,
    ) async {
      for (final entry in remote.entries) {
        if (removed >= maxOrphansPerRound) return;
        if (keep.contains(entry.key)) continue;
        // 时间未知 / 太新：这一轮不动它（宁可留一轮，也不误删别人刚传的文件）。
        if (entry.value.lastModified < 0 ||
            entry.value.lastModified > cutoff) {
          continue;
        }
        try {
          await client.delete(entry.value.url);
          removed++;
        } on WebDavException {
          // 单个删不掉不影响整轮，下一轮再试
        }
      }
    }

    if (photosListed) await sweep(photos, keepPhotos);
    if (thumbsListed && removed < maxOrphansPerRound) {
      await sweep(thumbs, keepThumbs);
    }
    return removed;
  }

  // ---------------------------------------------------------------- 快照编解码

  List<int> _encodeSnapshot(List<Bill> bills) {
    // 设备私有的 path / folder 不上传：既不能跨设备定位，也会暴露本机目录与 SAF URI。
    // size 要上传：另一台设备认领「同一张图」时靠（文件名 + 字节数）比对（见 Scanner）。
    final json = {
      'v': 2,
      'savedAt': DateTime.now().millisecondsSinceEpoch,
      'device': deviceName,
      'bills': bills.map((b) {
        final record = b.toJson();
        record
          ..remove('p')
          ..remove('fd');
        return record;
      }).toList(),
    };
    return Uint8List.fromList(utf8.encode(jsonEncode(json)));
  }

  ({Map<String, Bill> bills, bool hasDevicePaths}) _parseSnapshot(
    Uint8List? bytes,
  ) {
    if (bytes == null || bytes.isEmpty) {
      return (bills: {}, hasDevicePaths: false);
    }
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      // 「文件是空的」和「文件里不是本应用的数据」必须分开处理：
      // 前者可以当成全新远端，后者一旦当成空，就会用本机数据覆盖别人/别版本的文件。
      if (decoded is! Map) {
        throw WebDavException('远端 bills.json 顶层不是对象，已中止以免覆盖它');
      }
      if (!decoded.containsKey('bills')) {
        throw WebDavException('远端 bills.json 不是本应用的格式（缺少 bills 字段），已中止');
      }
      final list = decoded['bills'];
      if (list is! List) {
        throw WebDavException('远端 bills.json 的 bills 字段不是数组，已中止以免覆盖它');
      }
      final out = <String, Bill>{};
      var hasDevicePaths = false;
      for (final item in list) {
        if (item is! Map) {
          throw WebDavException('远端 bills.json 含有非对象账单条目，已中止以免覆盖它');
        }
        if ((item['p'] != null && item['p'] != '') ||
            (item['fd'] != null && item['fd'] != '')) {
          hasDevicePaths = true;
        }
        final bill = Bill.fromJson(Map<String, Object?>.from(item));
        if (bill.id.isEmpty) {
          throw WebDavException('远端 bills.json 含有缺少 id 的账单条目，已中止以免覆盖它');
        }
        out[bill.id] = bill;
      }
      return (bills: out, hasDevicePaths: hasDevicePaths);
    } on WebDavException {
      rethrow;
    } catch (_) {
      // 远端文件损坏：不覆盖它，本次按「远端为空」合并会把它写坏，
      // 所以这里抛出去让上层中止更安全。
      throw WebDavException('远端 bills.json 解析失败（文件可能已损坏）');
    }
  }

  /// 记录内容是否一致（忽略本机 path/folder 这类设备专属字段）。
  static bool _sameContent(Bill a, Bill b) =>
      a.name == b.name &&
      a.amountCents == b.amountCents &&
      a.confidence == b.confidence &&
      a.manual == b.manual &&
      a.note == b.note &&
      a.deleted == b.deleted &&
      a.thumb == b.thumb &&
      a.photo == b.photo &&
      a.updatedAt == b.updatedAt;

  static String _summary(
    int pushed,
    int pulled,
    int up,
    int down, {
    bool thumbsDirFlat = false,
    int photosUp = 0,
    int photosDown = 0,
    int photosSkipped = 0,
    bool photosDirFlat = false,
    int orphansRemoved = 0,
    String warning = '',
    bool etagUnsafe = false,
  }) {
    final parts = <String>[];
    if (pushed > 0) parts.add('上传 $pushed 条');
    if (pulled > 0) parts.add('拉取 $pulled 条');
    if (up > 0) parts.add('上传缩略图 $up 张');
    if (down > 0) parts.add('下载缩略图 $down 张');
    if (photosUp > 0) parts.add('上传原图 $photosUp 张');
    if (photosDown > 0) parts.add('下载原图 $photosDown 张');
    if (photosSkipped > 0) {
      parts.add(
        '$photosSkipped 张原图超过 '
        '${maxPhotoBytes >> 20}MB，未同步',
      );
    }
    if (orphansRemoved > 0) parts.add('清理远端孤儿文件 $orphansRemoved 张');
    if (thumbsDirFlat) parts.add('缩略图与记录同目录（该网盘不能建子目录）');
    if (photosDirFlat && (photosUp > 0 || photosDown > 0)) {
      parts.add('原图与记录同目录（该网盘不能建子目录）');
    }
    if (warning.isNotEmpty) parts.add(warning);
    if (etagUnsafe) {
      // 没有 ETag 时 If-Match 发不出去，等于裸写。不能悄悄降级。
      parts.add('该服务器未提供 ETag，本次写入没有并发保护');
    }
    return parts.isEmpty ? '已是最新，无需同步' : '同步完成：${parts.join('，')}';
  }
}

/// 给同步用的设备名（仅用于诊断，不影响合并逻辑）。
Future<String> detectDeviceName() async {
  if (Platform.isAndroid) return 'Android';
  if (Platform.isWindows) return 'Windows';
  return Platform.operatingSystem;
}
