import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../ocr/amount_reader.dart';

import '../data/app_dirs.dart';
import '../data/copy_plan.dart';
import '../data/export.dart';
import '../data/scanner.dart';
import '../data/store.dart';
import '../model/bill.dart';
import '../model/bill_query.dart';
import '../model/ledger_stats.dart';
import '../platform/photo_source.dart';
import '../platform/window_shell.dart';
import '../webdav/sync.dart';

/// 「一次性说明」的键。看过一次就记在 [UiPrefs.seenTips] 里，之后不再打扰。
///
/// 只放**纯说明性**的提示：危险操作（删除）的确认永远每次都问。
class TipKeys {
  TipKeys._();

  /// 刷新日期那段长说明（会把入库时间改成现在、必要时重建文件）。
  static const String refreshDate = 'refresh_date';

  /// 识别诊断卡片的长说明。
  static const String diagnose = 'diagnose';

  /// 贴边隐藏：第一次打开时说明「拖到边缘才会收」。
  static const String edgeHide = 'edge_hide';
}

/// 排序方式。
enum SortMode {
  amountAsc('金额 ↑'),
  amountDesc('金额 ↓'),
  timeDesc('时间 ↓'),
  importedDesc('导入 ↓');

  const SortMode(this.label);
  final String label;
}

/// 最近一次扫描的结构化摘要（只存在内存里，不写账本）。
///
/// 存在的理由：扫描结果原来只有一句 3 秒就消失的 toast，主界面工具栏只显示
/// 「上次扫描 X 分钟前」。想核对「这次到底更新了几张、还有几张没识别」时
/// 已经看不到了，只能再扫一遍。这里把 [ScanProgress] 的关键数字留下来，
/// 由主界面长期展示，点开还能看完整文案（=「识别诊断」用的同一份 [message]）。
class LastScanSummary {
  const LastScanSummary({
    this.total = 0,
    this.updated = 0,
    this.unrecognized = 0,
    this.loadFailed = 0,
    this.message = '',
  });

  /// 本次列到的图片总数。
  final int total;

  /// 本次新增或更新（金额/缩略图有变化）的条数。
  final int updated;

  /// 识别跑完但没得出金额的条数（含读图失败，界面只说「未识别」）。
  final int unrecognized;

  /// 连图片都没读出来的条数（HEIC/SAF/OOM），摘要卡里单独提一句。
  final int loadFailed;

  /// 扫描收尾的完整文案（诊断、点开摘要时展示）。
  final String message;

  bool get hasResult => message.isNotEmpty;
}

/// 应用状态：数据 + 扫描 + 同步 + 筛选排序。
///
/// 刻意只用一个 [ChangeNotifier]：界面规模不大，一个状态源比多层
/// Provider/Riverpod 更好读，也方便把「扫描中」「同步中」这类互斥状态集中管。
class AppController extends ChangeNotifier {
  AppController({
    required this.dirs,
    required this.store,
    required this.source,
  }) {
    scanner = Scanner(store: store, source: source, dirs: dirs);
    // 把图片源交给同步引擎：上传原图要按平台读文件（Android 是 SAF，桌面是文件系统）
    sync = SyncEngine(store, source: source);
  }

  final AppDirs dirs;
  final BillStore store;
  final PhotoSource source;
  late final Scanner scanner;
  late final SyncEngine sync;

  // ---- 筛选 / 排序
  SortMode _sort = SortMode.amountAsc;
  String _query = '';
  SortMode get sort => _sort;
  String get query => _query;

  /// 统计区间（默认「全部」，保持原来「打开就看到整本账」的行为）。
  ///
  /// 区间**同时用于筛选列表和统计**：切到某个月时列表只剩那个月的记录，
  /// 所以它必须进 [_visibleCache] 的失效键（漏了就是切了月份还显示旧数）。
  LedgerRange _range = const LedgerRange.all();
  LedgerRange get range => _range;

  // ---- 运行状态
  bool _busy = false;
  String _busyLabel = '';
  double _busyFraction = 0;
  bool _ready = false;

  bool get ready => _ready;
  bool get busy => _busy;
  String get busyLabel => _busyLabel;
  double get busyFraction => _busyFraction;

  /// 只读模式：数据目录 / 数据文件没成功读到，本次运行**绝不写盘**。
  ///
  /// 只读时 [BillStore.save] 是 no-op，界面必须常驻提示并把编辑/删除置灰，
  /// 否则用户的手工修改看起来成功、重启后全部消失。
  bool get readOnly => store.readOnly;

  /// 只读原因（数据目录不可用 / 文件损坏 / 读取失败），正常为空串。
  String get readOnlyReason => store.loadWarning;

  /// 只读模式下统一拦掉会写盘的任务入口，并说明原因。
  ///
  /// 只读时 `store.save()` 是 no-op、`prune*` 也拒绝执行，但扫描/导入/同步/刷新日期
  /// 仍会产生**文件级**副作用（写新缩略图、按空账本删掉 `thumbs/`+`media/` 里还在用的
  /// 文件、改相册的 MediaStore 记录）。这些必须从入口拦住，否则横幅上的「只读」承诺
  /// 不成立，用户还会看到「已保存」「已刷新」这类假成功。
  bool _blockedByReadOnly({bool silent = false}) {
    if (!store.readOnly) return false;
    if (!silent) showToast('只读模式：先按提示处理数据目录/数据文件后再操作');
    return true;
  }

  String _toast = '';
  int _toastSeq = 0;
  String get toast => _toast;
  int get toastSeq => _toastSeq;

  /// 带动作的 toast（目前只有「撤销」）。空串表示这条提示没有按钮。
  ///
  /// 放在 controller 而不是让页面自己弹 SnackBar：扫描/同步/编辑结果都从
  /// controller 产生，界面层只是唯一的显示出口；这样「撤销」在列表页和设置页
  /// （把编辑入口放过去时）都能用，不必复制一份。
  String _toastActionLabel = '';
  VoidCallback? _toastAction;
  String get toastActionLabel => _toastActionLabel;
  VoidCallback? get toastAction => _toastAction;

  /// 正在闪烁高亮的记录 id（「定位」跳转后闪一下）。
  String? _flashId;
  String? get flashId => _flashId;

  Timer? _autoSyncTimer;

  /// 扫描 / 同步互斥：有任务在跑时，后到的请求排队而不是被静默丢弃。
  bool _syncQueued = false;

  /// 用户点了「停止」。扫描在识别循环里检查，刷新日期在批处理里检查。
  bool _cancelRequested = false;

  /// 最近一次扫描的结果文案（不落盘，只给界面和诊断用）。
  String _lastScanMessage = '';
  String get lastScanMessage => _lastScanMessage;

  /// 最近一次扫描的结构化结果：主界面要长期显示「更新了 N 张 / 未识别 M 张」，
  /// 只留一句 3 秒就消失的 toast 等于没留（见 [LastScanSummary]）。
  LastScanSummary _lastScan = const LastScanSummary();
  LastScanSummary get lastScan => _lastScan;

  /// 当前正在跑的是扫描 / 刷新日期（决定界面上要不要显示「停止」）。
  bool _scanning = false;
  bool _refreshing = false;
  bool get cancellable => _scanning || _refreshing;

  /// 只表示「正在扫描相册」——底部按钮用它决定转圈还是显示「停止」。
  /// 不能复用 [busy]：同步时也在 busy，扫描按钮不该跟着变灰。
  bool get scanning => _scanning;

  /// 上一次扫描完成的时间（毫秒，取各目录 lastScanAt 的最大值；没扫过为 0）。
  int get lastScanAt =>
      store.folders.fold(0, (m, f) => f.lastScanAt > m ? f.lastScanAt : m);

  // ---------------------------------------------------------------- 缓存 / 节流

  /// [visibleBills] 的缓存：列表页每帧会取三次（列表、合计、底部计数），
  /// 500 条记录每次重排 + 重建列表是实打实的卡顿来源。
  ///
  /// 用 [BillStore.revision] 做失效判断，而不是在各个改动点手动清缓存——
  /// 后者漏一处就会显示旧数据（这是比卡顿更难查的 bug）。
  List<Bill>? _visibleCache;
  int _visibleCacheRevision = -1;
  String _visibleCacheQuery = '';
  SortMode? _visibleCacheSort;
  LedgerRange? _visibleCacheRange;
  int _visibleSumCache = 0;

  /// 区间统计的缓存。它不受查询/排序影响，只随数据和区间变化——
  /// 每帧重新遍历几百条虽然不慢，但没必要。
  LedgerStats _rangeStatsCache = LedgerStats.empty;
  int _rangeStatsRevision = -1;
  LedgerRange? _rangeStatsRange;

  /// 金额查询一个都没命中时的说明（「没有 ¥66 的记录」），正常为空串。
  /// 见 [BillQuery.missHint]：这时列表**不筛窄**，否则「定位」就没得跳了。
  String _queryNote = '';

  /// 出现 [queryNote] 时列表是不是「退回全量」。
  ///
  /// 金额查询没命中会保留全量（为了「定位」还能跳最接近的一张），
  /// 文字查询没命中则应该真的空列表——两种情况提示措辞不同，
  /// 界面靠这个标记决定要不要补一句「显示全部 N 张」。
  bool _queryNoteShowsAll = false;
  bool get queryNoteShowsAll => _queryNoteShowsAll;

  /// 扫描进度通知节流：一张图一次 notifyListeners 会让整页重建几百次，
  /// 进度条根本看不出区别，却把主线程占满（列表滚动会明显卡）。
  DateTime _lastProgressNotify = DateTime.fromMillisecondsSinceEpoch(0);

  /// 相同文案的 toast 在 4 秒内只弹一次：扫描 / 自动同步连点几下时
  /// 否则会排队弹一串一模一样的「已是最新，无需同步」。
  String _lastToast = '';
  DateTime _lastToastAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// dispose 之后还有异步回调（扫描收尾、同步、闪烁定时器）会走到这里。
  /// 不对已销毁的 ChangeNotifier 调 notifyListeners，否则直接抛
  /// 「A AppController was used after being disposed」。
  bool _disposed = false;

  // ---------------------------------------------------------------- 初始化

  /// 启动：只加载本地数据 + 一次轻量的自动同步，**不扫描相册**。
  ///
  /// 之前每次打开都会自动增量扫一遍相册（几百上千张的目录列一次就要好几秒，
  /// 首屏一直转圈），而且结果通常和上次完全一样。现在改成：
  ///  * 用户点「扫描识别」才真正去读相册（见 [scan]）；
  ///  * 需要开机自动扫描的人，可以在设置里打开「启动时自动扫描」。
  /// 自动同步仍然保留（它只传一份几十 KB 的快照，比列相册目录便宜得多，
  /// 而且不拉取的话另一台设备的改动永远看不到）。
  Future<void> init() async {
    try {
      // 已经载入过就不再读一次：重复 load 会把内存里刚改的东西（例如刚导入的目录）
      // 用磁盘上的旧快照覆盖掉，而且白白多一次 IO。
      if (!store.loaded) await store.load();
    } catch (e) {
      // 读盘失败（目录不可写 / 权限被撤）不能把界面永远卡在转圈上：
      // 照常进主界面，让用户能看到「导入相册」并自己处理。
      showToast('读取本地数据失败：$e');
    }
    _ready = true;
    _notify();
    if (store.loadWarning.isNotEmpty) showToast(store.loadWarning);

    // 窗口开关只有两个布尔值，读它不该挡首屏；通道不通也只是回落到默认值
    unawaited(loadWindowPrefs());

    // 「有没有相册目录」只决定要不要扫描，不该连同步一起跳过：
    // 新设备先填同步地址、还没导入相册时，正是最需要拉一次远端数据的时候。
    if (store.folders.isNotEmpty && store.prefs.autoScanOnBoot) {
      await scan(force: false, silent: true);
    }
    if (store.sync.configured && store.sync.autoSync) {
      await runSync(silent: true);
    }
  }

  // ---------------------------------------------------------------- 列表

  List<Bill> get allBills => store.bills;

  /// 当前筛选 + 排序后的列表（带缓存，见 [_visibleCache]）。
  List<Bill> get visibleBills {
    _ensureVisible();
    return _visibleCache!;
  }

  void _ensureVisible() {
    final rev = store.revision;
    final cached = _visibleCache;
    if (cached != null &&
        rev == _visibleCacheRevision &&
        _query == _visibleCacheQuery &&
        _sort == _visibleCacheSort &&
        _range == _visibleCacheRange) {
      return;
    }

    final q = _query.trim();
    // 区间先筛。统计条和列表共用同一个区间，否则会出现
    // 「统计说 2026年12月 12 笔、列表却还是 30 行」这种对不上的状态。
    var list = store.liveBills
        .where((b) => _range.contains(LedgerStats.ledgerTimeOf(b)))
        .toList();
    _queryNote = '';
    _queryNoteShowsAll = false;

    if (q.isNotEmpty) {
      final query = BillQuery(q);
      final hits = list.where(query.matches).toList();
      if (hits.isEmpty && query.isAmount) {
        // 金额一个都没命中时**不筛窄**：列表筛空之后「定位」就没法跳到最接近
        // 的那张了，改由工具条说明「没有 ¥66 的记录」（见 [queryNote]）。
        _queryNote = query.missHint;
        _queryNoteShowsAll = true;
      } else if (hits.isEmpty) {
        // 文字查询没命中：列表就该空着（退回全量会把「查不到」掩盖成「有记录」），
        // 但必须说清楚查的是什么，不然用户会以为记录丢了。
        _queryNote = '没有名称或备注包含「${query.text}」的记录';
        list = hits;
      } else {
        list = hits;
      }
    }

    final sorted = [...list];
    switch (_sort) {
      case SortMode.amountAsc:
        sorted.sort((a, b) {
          final x = a.amountCents;
          final y = b.amountCents;
          if (x == null && y == null) {
            return b.fileModified.compareTo(a.fileModified);
          }
          if (x == null) return 1;
          if (y == null) return -1;
          final c = x.compareTo(y);
          return c != 0 ? c : b.fileModified.compareTo(a.fileModified);
        });
        break;
      case SortMode.amountDesc:
        sorted.sort((a, b) {
          final x = a.amountCents;
          final y = b.amountCents;
          if (x == null && y == null) {
            return b.fileModified.compareTo(a.fileModified);
          }
          if (x == null) return 1;
          if (y == null) return -1;
          final c = y.compareTo(x);
          return c != 0 ? c : b.fileModified.compareTo(a.fileModified);
        });
        break;
      case SortMode.timeDesc:
        sorted.sort((a, b) => b.fileModified.compareTo(a.fileModified));
        break;
      case SortMode.importedDesc:
        sorted.sort((a, b) => b.importedAt.compareTo(a.importedAt));
        break;
    }

    _visibleCache = sorted;
    _visibleCacheRevision = rev;
    _visibleCacheQuery = _query;
    _visibleCacheSort = _sort;
    _visibleCacheRange = _range;
    _visibleSumCache = sorted.fold(0, (s, b) => s + (b.amountCents ?? 0));
  }

  int get visibleSumCents {
    // 借 _ensureVisible 把合计一起算掉，避免每次构建都再遍历一遍列表
    _ensureVisible();
    return _visibleSumCache;
  }

  /// 金额查询没命中时的提示（如「没有 ¥66 的记录」）；有命中或没查询时为空串。
  ///
  /// 文字查询没命中时这里是「没有名称或备注包含「xx」的记录」——两条路径
  /// 都必须有说明，否则空列表和「记录丢失」在界面上长得一模一样。
  String get queryNote {
    _ensureVisible();
    return _queryNote;
  }

  /// 当前区间内的统计（不受搜索框影响：统计条回答的是「这个月收了多少」）。
  LedgerStats get rangeStats {
    if (_rangeStatsRevision != store.revision || _rangeStatsRange != _range) {
      _rangeStatsCache = LedgerStats.of(store.liveBills, _range);
      _rangeStatsRevision = store.revision;
      _rangeStatsRange = _range;
    }
    return _rangeStatsCache;
  }

  /// 切换统计/筛选区间。
  void setRange(LedgerRange range) {
    if (_range == range) return;
    _range = range;
    _notify();
  }

  /// 上一月 / 下一月（[delta] = ±1）。当前是「全部」时先跳到本月，再继续翻。
  void stepRange(int delta) {
    setRange(_range.isAll ? LedgerRange.current() : _range.step(delta));
  }

  /// 回到「全部」。
  void showAllRange() => setRange(const LedgerRange.all());

  int get totalCount => store.count;
  int get totalSumCents => store.sumCents;

  void setSort(SortMode mode) {
    if (_sort == mode) return;
    _sort = mode;
    _notify();
  }

  void setQuery(String q) {
    if (_query == q) return;
    _query = q;
    _notify();
  }

  /// 跳到第一个匹配项：返回目标 id（界面负责滚动 + 闪烁）。
  ///
  /// 金额语义与筛选**共用一份**（[BillQuery.matches]）：输入 `66` 时列表里筛出来的
  /// 是 ¥66 ~ ¥66.99 这一档，定位就必须把这一档里的每一行都算命中。
  /// 以前用「金额等于区间下界」判断，¥66.5 永远匹配不到，于是列表只有一行却提示
  /// 「没有 ¥66 的记录，已跳到最接近的 ¥66.5」——自己跟自己矛盾。
  /// 只有整份可见列表**一行都没命中**时才走「最接近 + 说明」。
  String? locateByAmount(String text) {
    final query = BillQuery(text);
    if (query.isEmpty) {
      showToast('先输入金额，例如 31.5');
      return null;
    }
    final target = query.cents;
    if (target == null) {
      showToast('金额格式不对（最多两位小数，例如 31.5）');
      return null;
    }
    final list = visibleBills;
    if (list.isEmpty) {
      showToast('列表是空的');
      return null;
    }
    var hit = list.indexWhere(query.matches);
    if (hit < 0) {
      var bestDiff = 1 << 62;
      var bestIdx = -1;
      for (var i = 0; i < list.length; i++) {
        final c = list[i].amountCents;
        if (c == null) continue;
        final d = (c - target).abs();
        if (d < bestDiff) {
          bestDiff = d;
          bestIdx = i;
        }
      }
      hit = bestIdx;
      // 跳到了「最接近的」就必须说出来：不说就等于「点了没反应」，
      // 用户还会以为定位到了错的那张。
      if (bestIdx >= 0) {
        showToast(
          '没有 ¥${Bill.formatCents(target)} 的记录，'
          '已跳到最接近的 ¥${list[bestIdx].amountYuan}',
        );
      }
    }
    if (hit < 0) {
      showToast('没有找到金额');
      return null;
    }
    final id = list[hit].id;
    _flashId = id;
    _notify();
    Timer(const Duration(milliseconds: 1600), () {
      if (_flashId == id) {
        _flashId = null;
        _notify();
      }
    });
    return id;
  }

  // ---------------------------------------------------------------- 编辑

  /// 最近一次可撤销操作的「修改前快照」。只保留最后一笔。
  ///
  /// 刻意不做多级 undo：账本没有历史版本，多级撤销会和同步的 LWW 合并、
  /// 扫描的 `_stillOwned` 竞态缠在一起，很难说清「撤销三次」到底是什么。
  /// 用户真正需要的只是「刚点错了，退回去」。
  Bill? _undoBill;
  bool get canUndo => _undoBill != null;

  /// 记下修改前的快照；本来就是墓碑 / 不存在的记录不进入撤销。
  void _rememberForUndo(Bill? before) {
    _undoBill = (before == null || before.deleted) ? null : before;
  }

  void setAmount(String id, int? cents, {String? note}) {
    final before = store.byId(id);
    store.setAmount(id, cents, note: note);
    _rememberForUndo(before);
    _notify();
    _persist();
    _scheduleAutoSync();
    final cur = store.byId(id);
    if (cur == null) return;
    showToast(
      cur.amountCents == null
          ? '已撤回识别（下次扫描会重新尝试）'
          : '已保存 ¥${cur.amountYuan}',
      actionLabel: canUndo ? '撤销' : '',
      onAction: undoLast,
    );
  }

  void setNote(String id, String note) {
    final before = store.byId(id);
    store.setNote(id, note);
    _rememberForUndo(before);
    _notify();
    _persist();
    _scheduleAutoSync();
    showToast('备注已保存', actionLabel: canUndo ? '撤销' : '', onAction: undoLast);
  }

  void removeBill(String id) {
    final before = store.byId(id);
    store.remove(id);
    _rememberForUndo(before);
    _notify();
    _persist();
    _scheduleAutoSync();
    // 顺手把这条记录的缩略图/原图副本清掉（不等下一次扫描）
    unawaited(_pruneMediaLater());
    if (before != null) {
      showToast(
        '已删除「${before.name}」',
        actionLabel: canUndo ? '撤销' : '',
        onAction: undoLast,
      );
    }
  }

  /// 撤销上一次改金额 / 改备注 / 删除。
  ///
  /// 写回的是**修改前的整条记录**，所以连 `manual`/`confidence`/`note` 的语义
  /// 也一起复原（不会把「自动识别」误留成「手动」）。必须 bump `updatedAt`：
  /// 否则下次同步会被另一台设备上的旧值赢回来，撤销等于没做。
  void undoLast() {
    final prev = _undoBill;
    if (prev == null) {
      showToast('没有可撤销的操作');
      return;
    }
    _undoBill = null;
    final cur = store.byId(prev.id);
    final undoingDelete = cur != null && cur.deleted;
    store.put(prev.copyWith(updatedAt: DateTime.now().millisecondsSinceEpoch));
    _notify();
    _persist();
    _scheduleAutoSync();
    showToast(
      undoingDelete
          ? '已恢复「${prev.name}」：缩略图可能已被清理，重新扫描或同步后会补上'
          : '已撤销上一次修改',
    );
  }

  Future<void> _pruneMediaLater() async {
    try {
      await store.pruneThumbs();
      await store.pruneMedia();
    } catch (_) {
      // 清理失败不影响删除本身
    }
  }

  Future<void> _persist() async {
    try {
      await store.save();
    } catch (e) {
      showToast('保存失败：$e');
    }
  }

  /// 复制这张图到系统剪贴板（桌面端顶替「刷新日期」）。
  ///
  /// 来源按「先原图、后缩略图」两级取（见 [resolveCopyPlan]）：
  /// 从另一台设备同步来的记录，[Bill.path] 是那台设备的定位，在这台电脑上
  /// 并不存在；但缩略图已经随同步下载好了，列表里也看得见。这时直接判失败
  /// 就是「同步成功了，复制却失败」——所以用缩略图兜底，至少粘得出去。
  Future<void> copyImage(Bill bill) async {
    if (!source.supportsCopyImage) {
      showToast('当前平台不支持复制图片');
      return;
    }
    final plan = resolveCopyPlan(bill, dirs);
    if (!plan.canCopy) {
      showToast(plan.reason);
      return;
    }
    var ok = false;
    try {
      ok = await source.copyImage(plan.path);
    } catch (_) {
      ok = false;
    }
    if (!ok) {
      // 走到这里说明文件确实在（上面刚查过），失败的只可能是剪贴板本身：
      // 常见是别的程序（剪贴板管理器 / 远程桌面）正占着它。
      showToast('复制失败：系统剪贴板暂时不可用（可能被其他程序占用），请稍后重试');
      return;
    }
    showToast(
      plan.isFullSize
          ? '已复制图片，可直接粘贴到聊天窗口'
          : '已复制缩略图（原图太大或还没同步下来，这张是 256px 的预览图）',
    );
  }

  // ---------------------------------------------------------------- 目录

  Future<void> addFolder() async {
    if (_blockedByReadOnly()) return;
    try {
      final picked = await source.pickFolder();
      if (picked == null) return;
      final added = store.addFolder(picked.path, picked.name);
      if (!added) {
        showToast('这个目录已经导入过了');
        return;
      }
      await store.save();
      _notify();
      await scan(force: false);
    } catch (e) {
      showToast('导入失败：$e');
    }
  }

  Future<void> removeFolder(String id) async {
    store.removeFolder(id);
    await store.save();
    _notify();
  }

  // ---------------------------------------------------------------- 扫描

  /// 扫描相册（用户点「扫描识别」/「重新识别全部」时调用）。
  ///
  /// [force] 忽略文件修改时间，全部重新识别；[silent] 表示非用户主动触发
  /// （目前只有设置里打开的「启动时自动扫描」会用），此时不弹结果提示。
  Future<void> scan({bool force = false, bool silent = false}) async {
    if (_blockedByReadOnly(silent: silent)) return;
    if (_busy) {
      if (!silent) showToast('正在忙，稍后再试');
      return;
    }
    if (store.folders.isEmpty) {
      if (!silent) showToast('先导入一个相册文件夹');
      return;
    }
    _cancelRequested = false;
    // 扫描会改写账本：上一笔「撤销」快照这时已经过时，不能再拿来覆盖扫描结果
    _undoBill = null;
    // 新一轮开始先清掉上一轮摘要：扫描进行中工具栏还挂着上一轮的
    // 「更新 N 张 · M 张未识别」，会和新的进度条并排显示两个口径（B2）。
    _lastScan = const LastScanSummary();
    _lastScanMessage = '';
    _scanning = true;
    _setBusy(true, force ? '重新识别全部…' : '正在识别金额…', 0);
    try {
      final result = await scanner.scanAll(
        forceRecheck: force,
        // 用户主动点「扫描识别」时才重试未识别记录
        retryUnrecognized: !silent,
        onProgress: (p) {
          if (p.total > 0) {
            _setBusyThrottled(
              '识别 ${p.done}/${p.total} · ${p.currentName}',
              p.fraction,
            );
          } else {
            _setBusyThrottled(p.message.isEmpty ? '准备中…' : p.message, 0);
          }
        },
      );
      final stopped = _cancelRequested;
      if (stopped) {
        // 用户中途点「停止」：scanner 仍会返回半截 ScanProgress（已识别的是真实
        // 落盘结果），但它不是「最近一次扫描」的完整结果，写进摘要会让工具栏
        // 长期显示「时间来自本轮、数字是半截」的假象。文案必须说清已停止。
        _lastScan = const LastScanSummary();
        _lastScanMessage = '';
      } else {
        _lastScanMessage = result.message;
        _lastScan = LastScanSummary(
          total: result.total,
          updated: result.updated,
          unrecognized: result.failed,
          loadFailed: result.loadFailed,
          message: result.message,
        );
      }
      _setBusy(false, '', 0);
      _notify();
      if (stopped) {
        showToast('扫描已停止，已更新 ${result.updated} 张；本次结果不计入「上次扫描」');
      } else {
        // 用户亲手点的「扫描识别」一定要有回音（哪怕结果是「没变化」），
        // 否则点了没反应会让人以为按钮坏了；非用户触发（启动自动扫描）
        // 只在真有更新时说话，避免开机就弹一条没用的提示。
        if (!silent || result.updated > 0) showToast(result.message);
        if (result.updated > 0) _scheduleAutoSync();
      }
    } catch (e) {
      // 本轮没跑完：旧摘要和本次扫描时间可能已经对不上（时间刷新了、数字还是
      // 上一轮的），一起清掉，别让工具栏显示来源不明的数字（B2）。
      _lastScan = const LastScanSummary();
      _lastScanMessage = '';
      _setBusy(false, '', 0);
      showToast('扫描失败：$e');
    } finally {
      _scanning = false;
      _notify();
      _flushQueuedSync();
    }
  }

  /// 扫描期间被拒绝的同步请求，在这里补跑（不能直接丢，否则「启动 / 修改后自动同步」失效）。
  void _flushQueuedSync() {
    if (!_syncQueued) return;
    _syncQueued = false;
    if (!store.sync.configured) return;
    unawaited(runSync(silent: true));
  }

  // ---------------------------------------------------------------- 刷新日期

  Future<void> refreshDates(List<Bill> list) async {
    if (_blockedByReadOnly()) return;
    if (!source.supportsRefreshDate) {
      showToast('当前平台不支持刷新图片日期（该功能仅 Android 有效）');
      return;
    }
    if (list.isEmpty) return;
    if (_busy) {
      showToast('正在忙，稍后再试');
      return;
    }
    _cancelRequested = false;
    _refreshing = true;
    // 刷新会重建文件、改写 path：上一笔撤销快照已经过时
    _undoBill = null;
    _setBusy(true, '正在刷新日期…', 0);
    // 整段包在 try/finally 里：中间任何一步抛异常都不能把 _busy 留在 true
    // （那会让「扫描识别」按钮永久变灰、点了没反应）。
    var ok = 0;
    var fail = 0;
    var skipped = 0;
    final failures = <String>[];
    try {
      for (var i = 0; i < list.length; i++) {
        if (_cancelRequested) break;
        // 列表是点击那一刻的快照：这期间用户可能删了记录、也可能改了金额。
        // 一律按 id 重读当前值，绝不拿旧对象 copyWith 写回（那会把墓碑覆盖成未删除，
        // 而且 updatedAt 会被刷成现在，合并时连其他设备的墓碑都会输给它）。
        final cur = store.byId(list[i].id);
        if (cur == null || cur.deleted) {
          skipped++;
          continue;
        }
        if (cur.path.isEmpty) {
          fail++;
          continue;
        }
        // 目录可能已被移除（记录还留着）。此时 folder 为 null，但原生侧
        // 还有「所有文件访问权限」那条路线可以不靠 treeUri 生效，
        // 所以不能在这里直接跳过——只把拿得到的目录传下去。
        final folder = store.folderOf(cur);
        final r = await source.refreshDate(cur.path, folder?.path);
        if (r.ok) {
          ok++;
          // 走「重建新文件」路线时路径会变，必须回写，否则记录失效
          if (r.newPath.isNotEmpty && r.newPath != cur.path) {
            store.put(
              cur.copyWith(
                path: r.newPath,
                updatedAt: DateTime.now().millisecondsSinceEpoch,
              ),
            );
            // 原生侧是先删旧文件再返回新路径的：这里必须立刻落盘，
            // 否则中途被杀，记录就指向一个已不存在的文件（下次扫描会打墓碑）。
            await store.save();
          }
        } else {
          fail++;
          if (failures.length < 3) {
            final reason = r.message.isNotEmpty ? r.message : r.diagnosis;
            failures.add(reason.isEmpty ? cur.name : '${cur.name}：$reason');
          }
        }
        _setBusyThrottled('刷新 ${i + 1}/${list.length}', (i + 1) / list.length);
      }
    } catch (e) {
      showToast('刷新中断：$e');
    } finally {
      _refreshing = false;
      var saveWarning = '';
      try {
        await store.save();
      } catch (e) {
        saveWarning = '，保存失败：$e';
      }
      _setBusy(false, '', 0);
      _notify();
      final stopped = _cancelRequested && ok + fail + skipped < list.length;
      final detail = failures.isEmpty ? '' : '（${failures.join('；')}）';
      showToast(
        '已刷新 $ok 张${fail > 0 ? '，$fail 张失败' : ''}'
        '${skipped > 0 ? '，$skipped 张已删除已跳过' : ''}'
        '${stopped ? '，已停止' : ''}$detail$saveWarning',
      );
      // 刷新期间被挡住的同步请求，这里补跑（同 scan 的处理）
      _flushQueuedSync();
    }
  }

  // ---------------------------------------------------------------- 同步

  void updateSync(SyncConfig config) {
    store.setSync(config);
    _notify();
    unawaited(_persist());
  }

  /// 静默保存同步配置（设置页退出时用）。
  ///
  /// 刻意不 notifyListeners：调用发生在 dispose 里，此时树正在卸载，
  /// 通知会让别的组件 setState，直接抛「setState() called after dispose」。
  void saveSyncSilently(SyncConfig config) {
    store.setSync(config);
    unawaited(_persist());
  }

  Future<String> testSync() async {
    // 地址清空 / 写错时 WebDavClient 会抛 ArgumentError，这里必须兜住：
    // 否则设置页的「测试连接」会一直转圈（_testing 永远不回落）。
    if (!store.sync.configured) return '先填写服务器地址';
    try {
      final engine = SyncEngine(store, source: source);
      return await engine.testConnection();
    } catch (e) {
      return '测试失败：$e';
    }
  }

  Future<void> runSync({bool silent = false}) async {
    if (_blockedByReadOnly(silent: silent)) return;
    if (_busy) {
      // 扫描/刷新在跑：记下来，等它结束补跑，别把「自动同步」悄悄丢掉
      _syncQueued = true;
      if (!silent) showToast('正在忙，稍后自动同步');
      return;
    }
    if (!store.sync.configured) {
      if (!silent) showToast('先在设置里填写 WebDAV 地址');
      return;
    }
    _syncQueued = false;
    // 同步会把远端改动合并进来：上一笔撤销快照这时不能再用（会覆盖合并结果）
    _undoBill = null;
    _setBusy(true, '同步中…', 0);
    try {
      final result = await sync.run(
        onProgress: (p) {
          final label = p.message.isEmpty ? p.step : '${p.step} ${p.message}';
          _setBusyThrottled(
            label.trim(),
            p.fraction,
            interval: const Duration(milliseconds: 200),
          );
        },
      );
      _setBusy(false, '', 0);
      _notify();
      // 静默同步一句都不弹：成功时那句「已是最新」每天要弹好几次，
      // 失败时弹的又是一条用户当场没法处理的网络错误。
      // 结果都记在 store.sync.lastSyncMessage 里，界面上有入口能看到（见
      // [syncFailed]），不会「悄悄失败」。
      if (!silent) showToast(result.message);
    } catch (e) {
      _setBusy(false, '', 0);
      showToast('同步失败：$e');
    } finally {
      // 同步期间到达的请求（改数据后 8 秒触发的那次）必须补跑，
      // 否则它会被静默丢掉，用户的修改一直留在本机。
      _flushQueuedSync();
    }
  }

  /// 最近一次同步是否失败（启动时的静默同步失败不弹提示，靠这个标记告诉界面）。
  bool get syncFailed => store.sync.configured && !store.sync.lastSyncOk;

  void _scheduleAutoSync() {
    if (!store.sync.configured || !store.sync.autoSync) return;
    _autoSyncTimer?.cancel();
    _autoSyncTimer = Timer(const Duration(seconds: 8), () {
      unawaited(runSync(silent: true));
    });
  }

  // ---------------------------------------------------------------- 备注候选

  /// 编辑框里「最近用过的备注」：当前记录自带的排第一，其余按 `updatedAt` 倒序去重。
  ///
  /// 只看**未删除**的记录（墓碑上的备注已经没用了）；记录量在几百到几千条，
  /// 遍历一次可以忽略；刻意不缓存，否则刚改完备注候选还停在旧值上。
  /// 只取 [limit] 条，避免把编辑框撑成一面墙。
  List<String> noteSuggestions(Bill bill, {int limit = 8}) {
    final seen = <String>{};
    final out = <String>[];
    void add(String raw) {
      if (out.length >= limit) return;
      final note = raw.trim();
      if (note.isEmpty) return;
      if (seen.add(note)) out.add(note);
    }

    add(bill.note);
    // 只用还在用的备注：已删除（墓碑）记录的备注不该重新出现在候选里，
    // 否则用户刚删掉一位客户的记录，下次编辑又会被推荐同一个备注。
    final rest = store.liveBills
        .where((b) => b.id != bill.id && b.note.trim().isNotEmpty)
        .toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    for (final b in rest) {
      add(b.note);
      if (out.length >= limit) break;
    }
    return out;
  }

  // ---------------------------------------------------------------- 导出（桌面）

  /// 导出 CSV：落在 `<数据目录>/export/`，返回完整路径给界面展示/复制。
  ///
  /// 导出是**纯读**操作：不清理 `thumbs/`/`media/`，唯一的写就是 `export/` 里的产物。
  /// 但导出前会 `await store.save()` 把在途的保存刷完（界面上的 `_persist()` 是
  /// fire-and-forget）：否则备份里的 `data.json` 可能比 CSV/内存账本落后一笔。
  Future<ExportResult> exportCsv() async {
    if (store.readOnly) {
      return ExportResult.failure(
        '只读模式：账本没读全，先按提示处理数据目录/数据文件后再导出',
      );
    }
    try {
      await store.save();
    } catch (e) {
      return ExportResult.failure('导出前保存账本失败：$e');
    }
    final result = await LedgerExporter(
      dirs,
    ).exportCsv(store.allIncludingDeleted);
    if (!result.ok) showToast(result.message);
    return result;
  }

  /// 导出账本备份（`data.json` + 被引用的缩略图 + 清单），同样落在 `export/`。
  Future<ExportResult> exportBackup() async {
    if (store.readOnly) {
      return ExportResult.failure(
        '只读模式：账本没读全，先按提示处理数据目录/数据文件后再导出',
      );
    }
    // 备份会原样复制 data.json：先把待写的保存 flush 掉，保证备份里的账本
    // 不比内存/CSV 少最后一笔（`save()` 内部按队列串行，await 它就是 flush）。
    try {
      await store.save();
    } catch (e) {
      return ExportResult.failure('导出前保存账本失败：$e');
    }
    final result = await LedgerExporter(
      dirs,
    ).exportBackup(store.allIncludingDeleted);
    if (!result.ok) showToast(result.message);
    return result;
  }

  // ---------------------------------------------------------------- 诊断

  /// 数据目录里的 `.broken-*` 现场备份文件名（只读时设置页「关于」用来指路）。
  ///
  /// 列目录失败只返回空列表：这里只负责「告诉用户现场在哪」，
  /// 不能反过来把设置页弄崩。
  List<String> get brokenBackups {
    try {
      final names = <String>[
        for (final e in dirs.root.listSync())
          if (e is File && e.path.contains('.broken-')) e.uri.pathSegments.last,
      ];
      names.sort();
      return names;
    } catch (_) {
      return const <String>[];
    }
  }

  /// 识别诊断：把「读图 → 解码 → 识别」的中间结果摊开。
  ///
  /// 扫描只会在任一步失败时把记录留成「未识别」，界面上看不出卡在哪；
  /// 这里用第一条记录跑一遍并逐段报告，结果可以直接复制贴出来。
  Future<String> diagnoseRecognition() async {
    final buf = StringBuffer();
    buf.writeln('平台：${Platform.operatingSystem}');
    buf.writeln(
      '目录：${store.folders.isEmpty ? '（未导入）' : store.folders.map((f) => f.isSaf ? 'SAF' : f.path).join(' / ')}',
    );
    buf.writeln(
      '最近扫描：${_lastScanMessage.isEmpty ? '（还没扫过）' : _lastScanMessage}',
    );
    final bill = store.bills.isEmpty ? null : store.bills.first;
    if (bill == null) {
      buf.writeln('没有记录可诊断：先导入文件夹并扫描一次');
      return buf.toString();
    }
    buf.writeln('样本：${bill.name}');
    buf.writeln('路径：${bill.path}');
    try {
      final ocr = await source.loadForOcr(bill.path);
      if (ocr == null) {
        final err = source.loadError;
        buf.writeln('读图失败：${err.isEmpty ? '未知原因（没读到像素）' : err}');
      } else {
        buf.writeln('读图成功：${ocr.width}x${ocr.height}');
        final r = AmountReader.read(ocr.rgba, ocr.width, ocr.height);
        buf.writeln(
          '识别结果：${r.text ?? '（空）'}　置信度 ${(r.confidence * 100).toStringAsFixed(1)}%',
        );
      }
      final thumb = await source.makeThumbBytes(bill.path);
      buf.writeln('缩略图：${thumb == null ? '失败' : '${thumb.length} 字节'}');
    } catch (e) {
      buf.writeln('异常：$e');
    }
    return buf.toString();
  }

  // ---------------------------------------------------------------- 小工具

  /// 安全通知：dispose 之后（扫描收尾、定时器、同步回调）不再触碰已销毁的对象。
  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  /// 用户点「停止」：扫描会尽快收尾（已识别的会落盘），刷新日期在下一张前停。
  /// 同步不支持中断（一次 PUT 很快，打断反而可能留下半截状态）。
  void cancelBusy() {
    if (!_busy) return;
    _cancelRequested = true;
    scanner.cancel();
    showToast(_scanning ? '正在停止扫描…' : '正在停止…');
  }

  /// 弹一条提示。[actionLabel] 非空且给了 [onAction] 时，SnackBar 上会带一个按钮
  /// （目前只用于「撤销」）。不传动作的普通提示会把上一条动作清掉，
  /// 避免界面复用一个已经过期的「撤销」按钮。
  void showToast(
    String message, {
    String actionLabel = '',
    VoidCallback? onAction,
  }) {
    if (message.isEmpty) return;
    final now = DateTime.now();
    // 同一句话 4 秒内只弹一次：连点、自动同步重试时会连着弹一串一样的提示
    if (message == _lastToast && now.difference(_lastToastAt).inSeconds < 4) {
      return;
    }
    _lastToast = message;
    _lastToastAt = now;
    _toast = message;
    _toastActionLabel = actionLabel;
    _toastAction = actionLabel.isNotEmpty ? onAction : null;
    _toastSeq++;
    _notify();
  }

  // ---------------------------------------------------------------- 一次性说明

  /// 这条说明是否已经看过（看过就不再弹）。
  bool hasSeenTip(String key) => store.prefs.hasSeen(key);

  /// 标记「看过了」并落盘。之后的启动不会再弹同一个说明。
  Future<void> markTipSeen(String key) async {
    if (store.prefs.hasSeen(key)) return;
    store.setPrefs(store.prefs.markSeen(key));
    _notify();
    await _persist();
  }

  /// 设置页的「重新显示所有说明」：把已读记录清掉，下次操作时会再弹一次。
  Future<void> resetTips() async {
    store.setPrefs(store.prefs.clearTips());
    _notify();
    await _persist();
  }

  /// 启动时是否自动扫描（默认关）。
  bool get autoScanOnBoot => store.prefs.autoScanOnBoot;

  Future<void> setAutoScanOnBoot(bool value) async {
    store.setPrefs(store.prefs.copyWith(autoScanOnBoot: value));
    _notify();
    await _persist();
  }

  // ---------------------------------------------------------------- 窗口（Windows）

  /// 窗口的两个开关。存在 `%LOCALAPPDATA%\wxbills\window.ini`（runner 那边写），
  /// 不进 data.json：那是会被 WebDAV 同步到别的设备的账本。
  WindowPrefs _windowPrefs = const WindowPrefs();
  WindowPrefs get windowPrefs => _windowPrefs;

  Future<void> loadWindowPrefs() async {
    if (!WindowShell.isSupported) return;
    _windowPrefs = await WindowShell.load();
    _notify();
    // 贴边隐藏默认就是开的：如果只在"用户手动打开开关"时提示，默认用户
    // 永远看不到说明，第一次撞见窗口自己收起来只会当成 bug。
    if (_windowPrefs.edgeHide && !hasSeenTip(TipKeys.edgeHide)) {
      showToast('贴边隐藏已开启：点右上角 ⬆ 贴到屏幕顶部，鼠标离开就会收起');
      await markTipSeen(TipKeys.edgeHide);
    }
  }

  Future<void> setRememberWindow(bool value) async {
    final previous = _windowPrefs;
    _windowPrefs = _windowPrefs.copyWith(remember: value);
    _notify();
    // 失败就回滚：否则界面显示"已关闭"，实际上 runner 还是老样子，重启才发现
    if (!await WindowShell.save(_windowPrefs)) {
      _windowPrefs = previous;
      _notify();
      showToast('窗口设置没写进去，重启后会恢复默认');
    }
  }

  Future<void> setEdgeHide(bool value) async {
    final previous = _windowPrefs;
    _windowPrefs = _windowPrefs.copyWith(edgeHide: value);
    _notify();
    if (!await WindowShell.save(_windowPrefs)) {
      _windowPrefs = previous;
      _notify();
      showToast('贴边隐藏没生效：窗口通道不通');
      return;
    }
    if (!value || hasSeenTip(TipKeys.edgeHide)) return;
    // 开了却不知道怎么触发，会以为功能没生效 —— 只说一次
    showToast('点右上角的 ⬆ 把窗口贴到屏幕顶部；之后鼠标离开就会收起，碰到顶边弹回来');
    await markTipSeen(TipKeys.edgeHide);
  }

  /// 把窗口贴到屏幕顶部（Windows）。成功后鼠标离开就自动收起。
  Future<void> snapWindowToTop() async {
    final ok = await WindowShell.snapToTop();
    showToast(
      ok ? '已贴到屏幕顶部：鼠标离开会自动收起，碰到屏幕顶边弹回来' : '贴到顶部了，但不会自动收起：窗口比屏幕还高，先把它调矮一点再来一次',
    );
  }

  void _setBusy(bool busy, String label, double fraction) {
    _busy = busy;
    _busyLabel = label;
    _busyFraction = fraction;
    _notify();
  }

  /// 扫描进度的节流版：至少间隔 [interval] 才推一次界面，最后一条不丢
  /// （调用方在扫描结束时还会再 _setBusy 一次，所以收尾状态一定准确）。
  void _setBusyThrottled(
    String label,
    double fraction, {
    Duration interval = const Duration(milliseconds: 120),
  }) {
    final now = DateTime.now();
    if (now.difference(_lastProgressNotify) < interval) return;
    _lastProgressNotify = now;
    _setBusy(true, label, fraction);
  }

  /// 缩略图文件（不存在返回 null）。
  ///
  /// 走一层缓存：列表每帧都会为每个可见行问一次，`existsSync()` 是同步文件 IO，
  /// 一帧问十几次会把滚动卡住。缓存以 [BillStore.revision] 为界失效
  /// （扫描 / 同步写缩略图都会让 revision 变化）。
  final Map<String, bool> _thumbExists = {};
  int _thumbCacheRevision = -1;

  File? thumbFileOf(Bill bill) {
    if (bill.thumb.isEmpty) return null;
    if (_thumbCacheRevision != store.revision) {
      _thumbExists.clear();
      _thumbCacheRevision = store.revision;
    }
    final f = dirs.thumbFile(bill.thumb);
    final cached = _thumbExists[bill.thumb];
    if (cached == true) return f;
    if (cached == false) return null;
    final exists = f.existsSync();
    _thumbExists[bill.thumb] = exists;
    return exists ? f : null;
  }

  @override
  void dispose() {
    _disposed = true;
    _autoSyncTimer?.cancel();
    scanner.cancel();
    super.dispose();
  }
}
