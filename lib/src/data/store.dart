import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../model/bill.dart';
import 'app_dirs.dart';
import 'json_io.dart';

/// 一个图片来源目录。
///
/// [path] 是本机定位：Android 是 SAF 树 URI（`content://…`），桌面是绝对路径。
class SourceFolder {
  const SourceFolder({
    required this.id,
    required this.path,
    required this.name,
    required this.addedAt,
    this.lastScanAt = 0,
  });

  final String id;
  final String path;
  final String name;
  final int addedAt;
  final int lastScanAt;

  bool get isSaf => path.startsWith('content://');
  bool get isDesktopPath => !isSaf;

  Map<String, Object?> toJson() => {
    'id': id,
    'p': path,
    'n': name,
    'a': addedAt,
    's': lastScanAt,
  };

  static SourceFolder fromJson(Map<String, Object?> j) => SourceFolder(
    id: '${j['id'] ?? ''}',
    path: '${j['p'] ?? ''}',
    name: '${j['n'] ?? ''}',
    addedAt: (j['a'] as num?)?.toInt() ?? 0,
    lastScanAt: (j['s'] as num?)?.toInt() ?? 0,
  );

  SourceFolder copyWith({int? lastScanAt}) => SourceFolder(
    id: id,
    path: path,
    name: name,
    addedAt: addedAt,
    lastScanAt: lastScanAt ?? this.lastScanAt,
  );
}

/// 默认的 WebDAV 地址（坚果云）。
///
/// 选它当默认值是因为国内最省事：注册即用、支持「应用密码」、支持标准 WebDAV，
/// 不需要自建 NAS。地址末尾的 `wxbills` 是应用自己的目录，首次同步会自动创建。
const String kDefaultDavUrl = 'https://dav.jianguoyun.com/dav/wxbills';

/// WebDAV 同步配置。
class SyncConfig {
  const SyncConfig({
    this.url = '',
    this.username = '',
    this.password = '',
    this.allowInsecureTls = false,
    this.autoSync = true,
    this.lastSyncAt = 0,
    this.lastSyncMessage = '',
    this.lastSyncOk = true,
  });

  final String url;
  final String username;
  final String password;
  final bool allowInsecureTls;

  /// 启动 / 修改数据后自动同步。
  final bool autoSync;
  final int lastSyncAt;
  final String lastSyncMessage;

  /// 上一次同步是否成功。
  ///
  /// 以前界面靠 `lastSyncMessage.contains('失败')` 判断，属于拿文案当状态：
  /// 改一句措辞就会让图标失灵。现在成功与否是结构化字段，文案只负责显示。
  final bool lastSyncOk;

  bool get configured => url.trim().isNotEmpty;

  SyncConfig copyWith({
    String? url,
    String? username,
    String? password,
    bool? allowInsecureTls,
    bool? autoSync,
    int? lastSyncAt,
    String? lastSyncMessage,
    bool? lastSyncOk,
  }) => SyncConfig(
    url: url ?? this.url,
    username: username ?? this.username,
    password: password ?? this.password,
    allowInsecureTls: allowInsecureTls ?? this.allowInsecureTls,
    autoSync: autoSync ?? this.autoSync,
    lastSyncAt: lastSyncAt ?? this.lastSyncAt,
    lastSyncMessage: lastSyncMessage ?? this.lastSyncMessage,
    lastSyncOk: lastSyncOk ?? this.lastSyncOk,
  );
}

/// 界面偏好：只跟「怎么显示」有关，不参与同步。
///
/// 目前只有两件事：
///  * [seenTips]：哪些「一次性的说明弹窗」已经看过了。这些说明第一次看有用，
///    第二次就是噪音（例如「刷新日期会把入库时间改成现在」那段长文）。
///  * [autoScanOnBoot]：冷启动是否自动扫一遍相册。默认 **false** —— 相册动辄
///    几百上千张，每次打开都比对一遍既费电又卡首屏，结果通常和上次一样；
///    需要刷新时点一下「扫描识别」就行。
class UiPrefs {
  const UiPrefs({
    this.seenTips = const <String>{},
    this.autoScanOnBoot = false,
  });

  final Set<String> seenTips;
  final bool autoScanOnBoot;

  bool hasSeen(String key) => key.isNotEmpty && seenTips.contains(key);

  UiPrefs markSeen(String key) {
    if (key.isEmpty || seenTips.contains(key)) return this;
    return UiPrefs(
      seenTips: {...seenTips, key},
      autoScanOnBoot: autoScanOnBoot,
    );
  }

  UiPrefs copyWith({bool? autoScanOnBoot}) => UiPrefs(
    seenTips: seenTips,
    autoScanOnBoot: autoScanOnBoot ?? this.autoScanOnBoot,
  );

  /// 清空「已看过」记录：设置页的「重新显示所有说明」用。
  UiPrefs clearTips() =>
      UiPrefs(seenTips: const <String>{}, autoScanOnBoot: autoScanOnBoot);

  Map<String, Object?> toJson() => {
    'tips': seenTips.toList(),
    'autoScan': autoScanOnBoot,
  };

  static UiPrefs fromJson(Map<String, Object?> j) {
    final raw = j['tips'];
    final tips = <String>{
      if (raw is List)
        for (final t in raw)
          if (t is String && t.isNotEmpty) t,
    };
    return UiPrefs(seenTips: tips, autoScanOnBoot: j['autoScan'] == true);
  }
}

/// 全部本地数据：收款单 + 目录 + 同步配置 + 界面偏好。
///
/// 所有方法都在内存里操作，调用 [save] 才落盘（原子写；并发调用会排队串行执行）。
/// 注意：解码与模板匹配目前**仍在主 isolate 上跑**（扫几百张会明显掉帧），
/// 后续应把「解码 → OCR」整段搬进 `Isolate.run`；这里不再是"上层已负责"的状态。
class BillStore {
  BillStore(this.dirs);

  final AppDirs dirs;

  final Map<String, Bill> _bills = {};
  final List<SourceFolder> _folders = [];
  SyncConfig _sync = const SyncConfig();
  UiPrefs _prefs = const UiPrefs();

  bool _loaded = false;

  /// 数据文件读不出来时进入只读模式：本次运行**绝不写盘**。
  ///
  /// 否则「读失败 → 空账本 → 用户随手一次操作触发 save()」会把完好的
  /// data.json 覆盖成空快照，这是整份代码里唯一能一次性抹掉全部记录的动作。
  bool _readOnly = false;

  /// 数据文件损坏时的说明（启动后由界面提示用户「现场已备份到 …」）。
  String _loadWarning = '';

  bool get loaded => _loaded;
  bool get readOnly => _readOnly;
  String get loadWarning => _loadWarning;

  /// 数据版本号：任何会改变「列表应该显示什么」的操作都会 +1。
  /// 界面用它判断缓存是否还有效，省掉「每个改动点手动清缓存」这种必漏的写法。
  int _revision = 0;
  int get revision => _revision;

  SyncConfig get sync => _sync;

  /// 界面偏好（一次性提示的已读记录、启动是否自动扫描）。
  UiPrefs get prefs => _prefs;

  void setPrefs(UiPrefs prefs) {
    _prefs = prefs;
  }

  /// 所有未删除的收款单，按导入时间倒序（稳定的默认顺序）。
  List<Bill> get bills {
    final list = liveBills;
    list.sort((a, b) {
      final t = b.fileModified.compareTo(a.fileModified);
      return t != 0 ? t : a.id.compareTo(b.id);
    });
    return list;
  }

  /// 未删除的记录，**不排序**：上层要自己排时用它，避免同一份数据排两遍。
  List<Bill> get liveBills => _bills.values.where((b) => !b.deleted).toList();

  /// 含墓碑的全部记录（同步用）。
  List<Bill> get allIncludingDeleted => _bills.values.toList();

  List<SourceFolder> get folders => List.unmodifiable(_folders);

  Bill? byId(String id) => _bills[id];

  int get count => _bills.values.where((b) => !b.deleted).length;

  int get sumCents => _bills.values
      .where((b) => !b.deleted)
      .fold(0, (s, b) => s + (b.amountCents ?? 0));

  /// 还没识别出金额的条数（界面用来提示「要不要重新识别」）。
  int get unrecognizedCount =>
      _bills.values.where((b) => !b.deleted && b.amountCents == null).length;

  /// 需要人工核对的条数。
  int get reviewCount =>
      _bills.values.where((b) => !b.deleted && b.needsReview).length;

  // ---------------------------------------------------------------- 载入 / 保存

  Future<void> load() async {
    // 先清空再读：load() 可能被调用多次（init 里总会读一次，测试里还会预读一次）。
    // 以前只是往 _folders 里 add，重复读盘会让同一个目录出现两次 ——
    // 表现是每次扫描把同一个相册列两遍（时间翻倍），而且「移除文件夹」删不干净。
    _bills.clear();
    _folders.clear();
    _sync = const SyncConfig();
    _prefs = const UiPrefs();
    _loadWarning = '';
    _readOnly = false;
    try {
      await dirs.ensure();
    } catch (e) {
      // 数据目录本身建不出来（磁盘满 / 配额 / 权限被拦 / thumbs 被占成文件）：
      // 这时下面也一定读不到账本，必须和「读失败」同等对待。
      // 以前这里直接把异常抛给 init()——只弹一句提示就照常进主界面，
      // 而 store 既没置只读也没 loaded，下一次 save() 就会用空账本覆盖 data.json。
      _readOnly = true;
      _loaded = true;
      _loadWarning =
          '数据目录不可用（$e）。已进入只读模式，本次不会写入磁盘；'
          '请检查磁盘空间或目录权限后重启应用';
      _revision++;
      return;
    }
    Map<String, dynamic>? json;
    try {
      json = await readJsonFile(
        dirs.dataFile,
        onCorrupt: (path) {
          _readOnly = true;
          _loadWarning = '数据文件损坏，已备份到 $path；已进入只读模式，本次不会覆盖原文件';
        },
      );
    } catch (e) {
      // IO 失败（Windows 上被其他程序独占、目录权限被撤、磁盘掉线）：
      // 不是「文件坏了」，是「这次没读到」。带着空账本继续跑并允许写盘，
      // 下一次 save() 就会把原文件覆盖成空快照。
      _readOnly = true;
      _loaded = true;
      _loadWarning =
          '数据文件读取失败（$e）。已进入只读模式，本次不会写入磁盘；'
          '请关掉可能占用该文件的程序后重启应用';
      _revision++;
      return;
    }
    try {
      if (json != null) {
        final bills = json['bills'];
        if (bills is! List) {
          throw const FormatException('缺少有效的 bills 数组');
        }
        for (final item in bills) {
          if (item is! Map) {
            throw const FormatException('账单记录不是对象');
          }
          final bill = Bill.fromJson(Map<String, Object?>.from(item));
          if (bill.id.isEmpty) {
            throw const FormatException('账单记录缺少 id');
          }
          _bills[bill.id] = bill;
        }
        final folders = json['folders'];
        if (folders != null && folders is! List) {
          throw const FormatException('folders 不是数组');
        }
        if (folders is List) {
          for (final item in folders) {
            if (item is! Map) {
              throw const FormatException('图片目录记录不是对象');
            }
            _folders.add(
              SourceFolder.fromJson(Map<String, Object?>.from(item)),
            );
          }
        }
        final sync = json['sync'];
        if (sync != null && sync is! Map) {
          throw const FormatException('sync 不是对象');
        }
        if (sync is Map) {
          _sync = SyncConfig(
            url: '${sync['url'] ?? ''}',
            username: '${sync['user'] ?? ''}',
            password: '${sync['pass'] ?? ''}',
            allowInsecureTls: sync['insecure'] == true,
            autoSync: sync['auto'] != false,
            lastSyncAt: (sync['at'] as num?)?.toInt() ?? 0,
            lastSyncMessage: '${sync['msg'] ?? ''}',
            // 老数据没有这个键：默认按「成功」处理，不要一升级就顶一个失败图标。
            lastSyncOk: sync['ok'] != false,
          );
        }
        final prefs = json['prefs'];
        if (prefs != null && prefs is! Map) {
          throw const FormatException('prefs 不是对象');
        }
        if (prefs is Map) {
          _prefs = UiPrefs.fromJson(Map<String, Object?>.from(prefs));
        }
      }
    } catch (e) {
      // JSON 语法正确但结构损坏时也绝不能以部分/空账本继续落盘。
      _bills.clear();
      _folders.clear();
      _sync = const SyncConfig();
      _prefs = const UiPrefs();
      _readOnly = true;
      var backupPath = '${dirs.dataFile.path}.broken-*';
      try {
        backupPath =
            '${dirs.dataFile.path}.broken-${DateTime.now().millisecondsSinceEpoch}';
        await dirs.dataFile.copy(backupPath);
      } catch (_) {
        // 只读保护仍有效；备份失败不能导致原文件被覆盖。
      }
      _loadWarning =
          '数据文件格式异常（$e），现场已保留到 $backupPath；'
          '已进入只读模式，本次不会覆盖原文件';
    }
    _loaded = true;
    _revision++;
  }

  /// 落盘串行化：并发调用会排队，绝不出现两个写手同时动 `data.json.tmp`。
  ///
  /// 扫描（每 10 张一次）、同步、界面编辑都会调 `save()`，其中界面那几处是
  /// 不 await 就发出去的；两个 `writeAsString` 打同一个临时文件 = 写出半截 JSON，
  /// rename 之后就是账本损坏。这里用一个链把它们串起来。
  Future<void>? _saving;

  Future<void> save() {
    // 只读模式：读失败时内存里是空账本，写下去就是「静默清库」。
    // 没成功走完一次 load()（数据目录建不出来、load 还没被调用）同样不允许写：
    // 这是结构性的护栏，一次性覆盖「任何原因导致没读到盘却写盘」的整类路径。
    if (!_loaded || _readOnly) return Future<void>.value();
    final next = (_saving ?? Future<void>.value()).then(
      (_) => _writeSnapshot(),
    );
    // 链本身吞掉错误：一次失败不能让后续所有 save 都变成 rejected
    _saving = next.catchError((Object _) {});
    return next;
  }

  Future<void> _writeSnapshot() async {
    final payload = {
      'v': 2,
      'savedAt': DateTime.now().millisecondsSinceEpoch,
      'bills': _bills.values.map((b) => b.toJson()).toList(),
      'folders': _folders.map((f) => f.toJson()).toList(),
      'sync': {
        'url': _sync.url,
        'user': _sync.username,
        'pass': _sync.password,
        'insecure': _sync.allowInsecureTls,
        'auto': _sync.autoSync,
        'at': _sync.lastSyncAt,
        'msg': _sync.lastSyncMessage,
        'ok': _sync.lastSyncOk,
      },
      'prefs': _prefs.toJson(),
    };
    await writeJsonAtomic(dirs.dataFile, payload);
  }

  // ---------------------------------------------------------------- 目录

  bool addFolder(String path, String name) {
    if (_folders.any((f) => f.path == path)) return false;
    _folders.add(
      SourceFolder(
        id: newId(),
        path: path,
        name: name,
        addedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    _revision++;
    return true;
  }

  void removeFolder(String id) {
    _folders.removeWhere((f) => f.id == id);
    _revision++;
  }

  void touchFolder(String id, int at) {
    final i = _folders.indexWhere((f) => f.id == id);
    if (i < 0) return;
    _folders[i] = _folders[i].copyWith(lastScanAt: at);
    _revision++;
  }

  /// 按本机路径找所属目录（用于「刷新日期」定位 SAF 树 / 判断文件是否真的消失）。
  ///
  /// **匹配不到必须返回 null，绝不能退回「第一个目录」**：
  /// 从别的设备同步过来的记录带着那台设备的路径，本机根本没有这个文件。
  /// 如果这里随便返回一个目录，扫描时的「清理已删除文件」会把这些记录
  /// 当成已被删除而打上墓碑 —— 等于一台设备的扫描抹掉另一台的数据。
  ///
  /// 路径匹配必须带**段边界**：`/Pictures/Bills` 不能吃掉 `/Pictures/Bills-old/a.png`
  /// （SAF 的 tree URI 同理，`…%2FCamera` 与 `…%2FCamera2` 是两个目录）。
  SourceFolder? folderOf(Bill bill) {
    if (bill.folder.isNotEmpty) {
      for (final f in _folders) {
        if (f.id == bill.folder) return f;
      }
    }
    for (final f in _folders) {
      if (_isInside(f.path, bill.path)) return f;
    }
    return null;
  }

  /// [path] 是否位于目录 [base] 之内（按路径段比较，不是字符串前缀）。
  static bool _isInside(String base, String path) {
    if (base.isEmpty || path.isEmpty) return false;
    final b = base.replaceAll('\\', '/');
    final p = path.replaceAll('\\', '/');
    final prefix = b.endsWith('/') ? b : '$b/';
    return p.startsWith(prefix);
  }

  // ---------------------------------------------------------------- 收款单

  /// 插入或更新（同 id 覆盖）。
  void put(Bill bill) {
    _bills[bill.id] = bill;
    _revision++;
  }

  void putAll(Iterable<Bill> bills) {
    for (final b in bills) {
      _bills[b.id] = b;
    }
    _revision++;
  }

  /// 手工改金额。
  ///
  /// 填了金额 → 打上 `manual`，之后重新扫描不再覆盖。
  /// 清空金额 → 这是「撤回这次识别」，语义上等于回到未识别，**不能**锁成 manual：
  /// 以前统一 `manual: true`，用户想「清掉错识别、等下次扫描重认」时，这条记录
  /// 会永久显示「手动」且扫描/重识别都不再处理它（`Scanner` 的重试条件是
  /// `amountCents == null && !manual`），自动识别这条修复路径就断了。
  void setAmount(String id, int? cents, {String? note}) {
    final b = _bills[id];
    if (b == null) return;
    final cleared = cents == null;
    _bills[id] = b.copyWith(
      amountCents: cents,
      confidence: cleared ? 0 : 1,
      manual: !cleared,
      note: note,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    _revision++;
  }

  void setNote(String id, String note) {
    final b = _bills[id];
    if (b == null) return;
    _bills[id] = b.copyWith(
      note: note,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    _revision++;
  }

  /// 软删除（写墓碑，让删除也能同步到别的设备）。
  void remove(String id) {
    final b = _bills[id];
    if (b == null) return;
    _bills[id] = b.copyWith(
      deleted: true,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    _revision++;
  }

  /// 按 id 彻底删除记录（同步侧清理过期墓碑时用）。
  ///
  /// 只负责「移除」，是否该清由调用方决定——单独清本机是无效的，
  /// 下一次同步会把远端的墓碑合并回来（见 SyncEngine.run 的墓碑清理段）。
  int dropBills(Iterable<String> ids) {
    var removed = 0;
    for (final id in ids) {
      if (_bills.remove(id) != null) removed++;
    }
    if (removed > 0) _revision++;
    return removed;
  }

  /// 彻底清掉过期墓碑（默认 120 天）。
  ///
  /// ⚠️ 只在**本机**清是没用的：同步会把远端的同名墓碑原样合并回来。
  /// 生产代码不要在扫描里调它，过期墓碑的清理走 [SyncEngine.run]。
  int purgeTombstones({int olderThanMs = 120 * 24 * 3600 * 1000}) {
    final cutoff = DateTime.now().millisecondsSinceEpoch - olderThanMs;
    final gone = _bills.entries
        .where((e) => e.value.deleted && e.value.updatedAt < cutoff)
        .map((e) => e.key)
        .toList();
    for (final id in gone) {
      _bills.remove(id);
    }
    if (gone.isNotEmpty) _revision++;
    return gone.length;
  }

  // ---------------------------------------------------------------- 同步配置

  void setSync(SyncConfig config) {
    _sync = config;
  }

  /// 把同步结果写回配置。
  void recordSync(int at, String message, {bool ok = true}) {
    _sync = _sync.copyWith(
      lastSyncAt: at,
      lastSyncMessage: message,
      lastSyncOk: ok,
    );
  }

  // ---------------------------------------------------------------- 缩略图

  /// 读取缩略图字节（用于同步上传）。不存在返回 null。
  Future<List<int>?> readThumb(String name) async {
    if (name.isEmpty) return null;
    final f = dirs.thumbFile(name);
    if (!await f.exists()) return null;
    return f.readAsBytes();
  }

  /// 缩略图字节数；没有这个文件返回 null。
  ///
  /// 同步时先用它判断要不要读整份字节——否则每次同步都要把几百张缩略图读进内存，
  /// 只为了比较大小。
  Future<int?> thumbLength(String name) async {
    if (name.isEmpty) return null;
    try {
      return await dirs.thumbFile(name).length();
    } catch (_) {
      return null;
    }
  }

  Future<void> writeThumb(String name, List<int> bytes) async {
    await dirs.thumbDir.create(recursive: true);
    final f = dirs.thumbFile(name);
    final tmp = File(p.join(dirs.thumbDir.path, '$name.tmp'));
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(f.path);
    // 同步下载回来的缩略图也要让「文件是否存在」的缓存失效，
    // 否则列表会一直显示占位图，直到下次数据变更才突然出现图片。
    _revision++;
  }

  // ---------------------------------------------------------------- 原图（同步）

  /// 本地同步原图的字节数；没有这个文件返回 null。
  ///
  /// 和缩略图一样，先比大小再决定要不要读整份字节 / 重新下载。
  Future<int?> mediaLength(String name) async {
    if (name.isEmpty) return null;
    try {
      return await dirs.mediaFile(name).length();
    } catch (_) {
      return null;
    }
  }

  bool hasMedia(String name) =>
      name.isNotEmpty && dirs.mediaFile(name).existsSync();

  File? mediaFileOf(String name) {
    if (name.isEmpty) return null;
    final f = dirs.mediaFile(name);
    return f.existsSync() ? f : null;
  }

  /// 读本地同步原图的字节（远端文件被误删时用它补传）。没有返回 null。
  Future<Uint8List?> readMedia(String name) async {
    if (name.isEmpty) return null;
    try {
      final f = dirs.mediaFile(name);
      if (!await f.exists()) return null;
      return await f.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  /// 落一份下载回来的原图（先写 .tmp 再 rename，断电不会留下半张图）。
  Future<void> writeMedia(String name, List<int> bytes) async {
    await dirs.mediaDir.create(recursive: true);
    final f = dirs.mediaFile(name);
    final tmp = File(p.join(dirs.mediaDir.path, '$name.tmp'));
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(f.path);
  }

  /// 删掉 `media/` 里的这份同步原图副本（记录自己已有本机原图时用它回收空间）。
  ///
  /// 只动 `<support>/media/` 这份**副本**，记录的本机原图（`path`）永远不碰；
  /// 与 [pruneMedia] 一样受只读护栏约束。
  Future<void> deleteMedia(String name) async {
    if (_readOnly || name.isEmpty) return;
    try {
      final f = dirs.mediaFile(name);
      if (await f.exists()) await f.delete();
    } catch (_) {
      // 删不掉就算了：最坏是多占一份空间，下次同步/扫描还会再试。
    }
  }

  /// 清掉没有对应记录（或记录已删）的同步原图。
  ///
  /// 只动 `<support>/media/` 这份**副本**：记录里的本机原图（`path`）永远不碰。
  Future<int> pruneMedia() async {
    // 只读模式下内存账本可能是空的（读盘失败），拿它当「保留清单」会把
    // 账本仍在引用的原图全删掉——文件级写入也必须受只读护栏约束。
    if (_readOnly) return 0;
    if (!await dirs.mediaDir.exists()) return 0;
    // 以「记录引用的文件名」为准，而不是从文件名反推 id：
    // 后者等于把 `<id>.<ext>` 这个约定硬编码进清理逻辑，任何命名变化
    // （或旧数据、测试数据）都会把还在用的文件删掉。
    final keep = <String>{
      for (final b in _bills.values)
        if (!b.deleted && b.photo.isNotEmpty) b.photo,
    };
    var removed = 0;
    await for (final e in dirs.mediaDir.list()) {
      if (e is! File) continue;
      if (keep.contains(p.basename(e.path))) continue;
      try {
        await e.delete();
        removed++;
      } catch (_) {}
    }
    return removed;
  }

  /// 清掉没有对应记录（或记录已删）的缩略图。
  Future<int> pruneThumbs() async {
    // 同 pruneMedia：只读时内存账本是空的，绝不能拿空清单去删账本引用的缩略图。
    if (_readOnly) return 0;
    if (!await dirs.thumbDir.exists()) return 0;
    // 同 pruneMedia：按「记录引用的文件名」保留，别从文件名反推 id。
    final keep = <String>{
      for (final b in _bills.values)
        if (!b.deleted && b.thumb.isNotEmpty) b.thumb,
    };
    var removed = 0;
    await for (final e in dirs.thumbDir.list()) {
      if (e is! File) continue;
      if (keep.contains(p.basename(e.path))) continue;
      try {
        await e.delete();
        removed++;
      } catch (_) {}
    }
    if (removed > 0) _revision++;
    return removed;
  }
}
