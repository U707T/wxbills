import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../model/bill.dart';
import '../../model/ledger_stats.dart';
import '../../platform/window_shell.dart';
import '../app_controller.dart';
import '../layout.dart';
import '../theme.dart';
import '../widgets/bill_tile.dart';
import '../widgets/ui_kit.dart';

/// 主页面：收款单列表（搜索 + 排序 + 定位 + 扫描 + 同步）。
class BillsPage extends StatefulWidget {
  const BillsPage({
    super.key,
    required this.controller,
    required this.onOpenSettings,
  });

  final AppController controller;
  final VoidCallback onOpenSettings;

  @override
  State<BillsPage> createState() => _BillsPageState();
}

class _BillsPageState extends State<BillsPage> {
  final _searchCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  final _searchFocus = FocusNode();
  final _itemKeys = <String, GlobalKey>{};

  AppController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    c.addListener(_onChanged);
    _searchCtrl.text = c.query;
    _searchHadText = _searchCtrl.text.isNotEmpty;
    // 输入框的清空按钮显隐取决于「当前是否为空」，所以要跟着输入变化重建；
    // 之前只在 setState 时才刷，输入后 ✕ 一直不出现。
    _searchCtrl.addListener(_onSearchChanged);
  }

  bool _searchHadText = false;

  /// 输入防抖：每敲一个字就全量过滤 + 排序 + 整页重建，几百条时会明显掉帧。
  Timer? _queryDebounce;

  void _onQueryChanged(String value) {
    _queryDebounce?.cancel();
    _queryDebounce = Timer(const Duration(milliseconds: 200), () {
      c.setQuery(value);
    });
  }

  void _onSearchChanged() {
    final has = _searchCtrl.text.isNotEmpty;
    if (has == _searchHadText) return;
    _searchHadText = has;
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    c.removeListener(_onChanged);
    _queryDebounce?.cancel();
    _searchCtrl.removeListener(_onSearchChanged);
    _searchCtrl.dispose();
    _scrollCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (!mounted) return;
    // 顺手把已经不在筛选结果里的 key 清掉：数量自然收敛到"一屏多一点"。
    // （以前是在 build 里为**全部**记录 putIfAbsent 再全量做差集，见 _keyFor）
    final visible = {for (final b in c.visibleBills) b.id};
    _itemKeys.removeWhere((id, _) => !visible.contains(id));
    setState(() {});
  }

  /// 只为"真正构建出来的行"建 GlobalKey。
  ///
  /// GlobalKey 只有一个用途：`_locate()` 里做一次精确对齐（`ensureVisible`）。
  /// 屏外的行本来就没有 context，提前给 500 条记录各建一个 key 纯属首帧白花。
  GlobalKey _keyFor(String id) => _itemKeys.putIfAbsent(id, GlobalKey.new);

  // ---------------------------------------------------------------- 定位

  Future<void> _locate() async {
    // 防抖可能还没把最新输入交给 controller（例如输入后立刻按回车），
    // 定位前先同步一次，保证「看到的输入」和「筛选结果」是同一份。
    c.setQuery(_searchCtrl.text);
    final id = c.locateByAmount(_searchCtrl.text);
    if (id == null) return;
    FocusScope.of(context).unfocus();
    // 等一帧，让列表按新的筛选结果重建
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || !_scrollCtrl.hasClients) return;

    final bills = c.visibleBills;
    final index = bills.indexWhere((b) => b.id == id);
    if (index < 0) return;

    // 第一段：按「下标 × 行高」直接跳过去。
    // 不能依赖 GlobalKey 的 context——ListView 是懒构建的，屏外 item 根本没有
    // context，旧实现的兜底是 animateTo(0)，于是「定位」变成了「跳回顶部」。
    final extent = _tileExtent();
    final target =
        (index * extent).clamp(0.0, _scrollCtrl.position.maxScrollExtent);
    await _scrollCtrl.animateTo(target,
        duration: const Duration(milliseconds: 260), curve: Curves.easeOutCubic);
    if (!mounted) return;

    // 第二段：目标已进入视口附近，它的 key 这时才构建出来，做一次精确对齐。
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    final ctx = _itemKeys[id]?.currentContext;
    if (ctx != null && ctx.mounted) {
      await Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 160),
        alignment: 0.25,
        curve: Curves.easeOutCubic,
      );
    }
  }

  /// 单条记录占的高度：卡片（缩略图 58 + 上下内边距 20）+ 间隔 8。
  /// 优先量已经渲染出来的卡片，量不到再退回常量。
  double _tileExtent() {
    for (final key in _itemKeys.values) {
      final box = key.currentContext?.findRenderObject();
      if (box is RenderBox && box.hasSize && box.size.height > 0) {
        return box.size.height + 8;
      }
    }
    return 86;
  }

  // ---------------------------------------------------------------- 编辑

  Future<void> _editBill(Bill bill) async {
    final result = await showDialog<_EditResult>(
      context: context,
      builder: (_) => _AmountDialog(
        bill: bill,
        // 备注候选在打开对话框时算一次：同一位客户/同一种来源的备注
        // 反复手打是最常见的小摩擦（B6）
        noteSuggestions: c.noteSuggestions(bill),
      ),
    );
    if (result == null) return;
    // cleared = 撤回这次识别，回到「未识别」；value = 正常落盘
    c.setAmount(
      bill.id,
      result.kind == _EditKind.cleared ? null : result.cents,
      note: result.note,
    );
  }

  /// 刷新图片日期。
  ///
  /// 那段「会把入库时间改成现在、必要时重建文件」的说明只在**第一次**弹，
  /// 之后直接执行（同一句话每次点都看一遍纯属噪音）。想再看一次：
  /// 设置 → 重新显示所有说明。
  Future<void> _confirmRefresh(List<Bill> list) async {
    if (list.isEmpty) return;
    if (c.hasSeenTip(TipKeys.refreshDate)) {
      await c.refreshDates(list);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('刷新 ${list.length} 张图片的日期'),
        content: const SizedBox(
          width: 360,
          child: Text(
            '会把图片的「入库时间」改成现在——QQ 和相册判定新增图片看的就是这个，'
            '只改文件修改时间是没用的。\n\n'
            '改不动媒体库时，会在同一目录重建一个新文件（内容不变）再删掉旧的，'
            '这样必被当成新图；新建失败则旧文件原样保留。\n\n'
            '这条说明只显示这一次，之后点「刷新日期」会直接开始。',
            style: TextStyle(fontSize: 13, height: 1.6),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true), child: const Text('开始')),
        ],
      ),
    );
    if (ok == true) {
      await c.markTipSeen(TipKeys.refreshDate);
      await c.refreshDates(list);
    }
  }

  /// 标题栏副标题：当前区间的合计 + 异常项（A3）。
  ///
  /// 口径必须和列表筛选同源（都用 [AppController.range]）：否则切到某个月后，
  /// 标题还写着整本账的「共 N 张 · 合计 ¥X」，和下面的区间条并排就是两个
  /// 对不上的数字。区间条只负责切区间，不再重复同一份合计。
  String _subtitle() {
    final stats = c.rangeStats;
    final buf = StringBuffer();
    if (!c.range.isAll) buf.write('${c.range.label} · ');
    buf.write(
        '共 ${stats.count} 张 · 合计 ¥${Bill.formatCents(stats.sumCents)}');
    if (stats.unrecognized > 0) {
      buf.write(' · ${stats.unrecognized} 张未识别');
    }
    if (stats.review > 0) {
      buf.write(' · ${stats.review} 张待核对');
    }
    return buf.toString();
  }

  /// 统计区间条（月度/全部）：只负责「切区间」和标出正在看哪一段。
  ///
  /// 合计/笔数已经上移到标题栏副标题（同一份 [LedgerStats]，同一口径），
  /// 这里再写一遍就是同屏两个合计（A3 反馈的问题）。
  Widget _rangeBar({required bool narrow}) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final active = !c.range.isAll;
    final label = c.range.label;
    return Container(
      decoration: BoxDecoration(
        color: dark ? Palette.darkCard : Palette.card,
        border: Border(
          bottom: BorderSide(color: dark ? Palette.darkLine : Palette.line),
        ),
      ),
      padding: EdgeInsets.fromLTRB(narrow ? 6 : 10, 2, narrow ? 6 : 10, 2),
      child: ContentWidth(
        child: Row(
          children: [
            IconButton(
              onPressed: () => c.stepRange(-1),
              tooltip: active ? '上一月' : '跳到本月',
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 32, height: 30),
              icon: Icon(
                Icons.chevron_left,
                size: 20,
                color: dark ? Palette.darkTextDim : Palette.textDim,
              ),
            ),
            Expanded(
              child: Tooltip(
                message: active
                    ? '列表与标题合计都按这一月统计，点「全部」看整本账'
                    : '点 ‹ › 按月看，或点右侧「本月」',
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: narrow ? 11 : 12,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                    color: active
                        ? Palette.greenDark
                        : (dark ? Palette.darkText : Palette.text),
                  ),
                ),
              ),
            ),
            IconButton(
              onPressed: () => c.stepRange(1),
              tooltip: active ? '下一月' : '跳到本月',
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 32, height: 30),
              icon: Icon(
                Icons.chevron_right,
                size: 20,
                color: dark ? Palette.darkTextDim : Palette.textDim,
              ),
            ),
            TextButton(
              onPressed: active
                  ? c.showAllRange
                  : () => c.setRange(LedgerRange.current()),
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 30),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                active ? '全部' : '本月',
                style: TextStyle(fontSize: narrow ? 11 : 12),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 最近一次扫描的完整摘要（B2）：工具栏那行被截断时，点开看全文。
  Future<void> _showScanSummary() async {
    final scan = c.lastScan;
    if (!scan.hasResult) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('最近一次扫描'),
        content: SizedBox(
          width: 400,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '共 ${scan.total} 张 · 更新 ${scan.updated} 张 · '
                  '未识别 ${scan.unrecognized} 张',
                  style: const TextStyle(fontSize: 13, height: 1.6),
                ),
                if (scan.loadFailed > 0)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      '其中 ${scan.loadFailed} 张连图片都没读出来（HEIC 解码失败、'
                      'SAF 授权抖动、大图内存不足等），不是识别算法的问题。',
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.5,
                        color: Palette.amber,
                      ),
                    ),
                  ),
                const SizedBox(height: 10),
                SelectableText(
                  scan.message,
                  style: const TextStyle(fontSize: 12.5, height: 1.6),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  /// 工具条右侧那句：没筛选时显示「上次扫描 + 最近一次结果」，有筛选时显示筛选结果。
  ///
  /// 以前这里永远是「当前 N 张 · ¥X」，没筛选时和标题栏的「共 N 张 · 合计 ¥X」
  /// 完全重复。现在把位置让给「上次扫描」——启动不再自动扫描之后，
  /// 数据是什么时候的必须一眼能看到。
  String _toolbarHint() {
    if (c.query.trim().isEmpty) {
      final at = c.lastScanAt;
      final base = at == 0
          ? (c.totalCount == 0 ? '还没扫描过' : '未记录扫描时间')
          : '上次扫描 ${_ago(at)}';
      // B2：扫描结果不能只靠一句 3 秒 toast——「更新了几张、还有几张没识别」
      // 要长期留在主界面上；点这一行能看完整摘要（含读图失败等细节）。
      final scan = c.lastScan;
      if (!scan.hasResult) return base;
      final buf = StringBuffer(base);
      buf.write(' · 更新 ${scan.updated} 张');
      if (scan.unrecognized > 0) buf.write(' · ${scan.unrecognized} 张未识别');
      return buf.toString();
    }
    // 金额一个都没命中时列表是全量的（为了「定位」还能跳到最接近的一张），
    // 必须说清「不是没反应，是这个金额没有」，否则用户只会以为搜索框坏了。
    final miss = c.queryNote;
    if (miss.isNotEmpty) {
      return c.queryNoteShowsAll ? '$miss，显示全部 ${c.visibleBills.length} 张' : miss;
    }
    return '当前 ${c.visibleBills.length} 张 · ¥${Bill.formatCents(c.visibleSumCents)}';
  }

  static String _ago(int ms) {
    final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
    if (d.inMinutes < 1) return '刚刚';
    if (d.inMinutes < 60) return '${d.inMinutes} 分钟前';
    if (d.inHours < 24) return '${d.inHours} 小时前';
    return '${d.inDays} 天前';
  }

  // ---------------------------------------------------------------- 只读提示

  /// 只读模式常驻警示条。
  ///
  /// 只读时 `store.save()` 是 no-op：改金额、改备注、删除、扫描收尾全都不会落盘。
  /// 启动时那句 toast 3 秒就没了，之后用户会以为操作成功、重启才发现白干——
  /// 所以这里必须常驻，并给出原因与数据目录路径（让用户自己去找现场）。
  Widget _readOnlyBanner() {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final reason = c.readOnlyReason;
    return Container(
      width: double.infinity,
      color: dark ? const Color(0xFF3A2E1C) : const Color(0xFFFFF4E0),
      padding: const EdgeInsets.fromLTRB(14, 8, 10, 8),
      child: ContentWidth(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.lock_outline, size: 18, color: Palette.amber),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    '只读模式：本次修改不会保存',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: Palette.amber,
                    ),
                  ),
                ),
                TextButton.icon(
                  onPressed: () async {
                    await Clipboard.setData(
                      ClipboardData(text: c.dirs.root.path),
                    );
                    c.showToast('数据目录路径已复制');
                  },
                  icon: const Icon(Icons.copy_all_outlined, size: 15),
                  label: const Text(
                    '复制数据目录路径',
                    style: TextStyle(fontSize: 11.5),
                  ),
                  style: TextButton.styleFrom(
                    foregroundColor: Palette.amber,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 30),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ],
            ),
            if (reason.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                reason,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  height: 1.45,
                  color: dark ? Palette.darkTextDim : Palette.textDim,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 构建

  @override
  Widget build(BuildContext context) {
    final bills = c.visibleBills;
    // 窄布局：Windows 上把窗口拖窄（runner 允许到 360）时，同一套界面换成
    // 「一列列表」的排版 —— 头部收图标、排序独占一行、底部按钮用短标签。
    final narrow = AppLayout.isNarrow(context);

    return Column(
      children: [
        GreenHeader(
          title: '收款单管理',
          subtitle: _subtitle(),
          compact: narrow,
          actions: narrow ? _narrowHeaderActions() : _wideHeaderActions(),
        ),
        // 只读模式常驻警示：不可关闭，保证任何时刻用户都知道「改也不会保存」
        if (c.readOnly) _readOnlyBanner(),
        // 月度/全部统计条：用户日常真正要回答的是「这个月收了多少」
        _rangeBar(narrow: narrow),
        _toolbar(narrow: narrow),
        if (c.busy)
          BusyBar(
            label: c.busyLabel,
            fraction: c.busyFraction,
            onCancel: c.cancellable ? c.cancelBusy : null,
          ),
        Expanded(
          child: bills.isEmpty
              ? EmptyHint(
                  icon: Icons.receipt_long_outlined,
                  title: c.store.folders.isEmpty ? '还没有导入相册' : '没有收款单',
                  detail: c.store.folders.isEmpty
                      ? '授权一个存放收款单截图的文件夹，\n应用会自动识别每张图的金额并按金额排序。'
                      : c.query.trim().isNotEmpty
                          ? '${c.queryNote.isNotEmpty ? c.queryNote : '当前筛选条件下没有记录。'}'
                              '${c.range.isAll ? '' : '\n当前只看 ${c.range.label}；点上方「全部」查看整本账。'}'
                          : c.totalCount == 0
                              // 启动不再自动扫描，所以「有目录但没记录」时
                              // 直接告诉用户下一步该点哪里，而不是让他以为相册是空的
                              ? '相册还没扫描过。\n点下面的「扫描识别」读取一次即可，之后只有你点它才会刷新。'
                              : !c.range.isAll
                                  ? '${c.range.label}没有记录。\n点上方「全部」查看整本账，或用 ‹ › 翻到别的月份。'
                                  : '相册里没有新的图片。',
                  action: c.store.folders.isEmpty
                      ? FilledButton.icon(
                          // 只读模式：任何会写盘的操作都置灰，别给用户「点了就行」的假象
                          onPressed: c.readOnly ? null : c.addFolder,
                          icon: const Icon(Icons.folder_open, size: 18),
                          label: const Text('导入文件夹'),
                        )
                      : c.totalCount == 0 && c.query.trim().isEmpty
                          ? FilledButton.icon(
                              onPressed: c.readOnly
                                  ? null
                                  : () => c.scan(force: false),
                              icon: const Icon(Icons.document_scanner_outlined, size: 18),
                              label: const Text('扫描识别'),
                            )
                          : null,
                )
              : ContentWidth(
                  child: ListView.separated(
                    controller: _scrollCtrl,
                    // 窄窗口本来就只有 360px，两侧留白从 14 收到 10，
                    // 一行能多放 8px 的金额/备注
                    padding: EdgeInsets.fromLTRB(
                        narrow ? 10 : 14, 10, narrow ? 10 : 14, 20),
                    itemCount: bills.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (context, i) {
                      final b = bills[i];
                      return KeyedSubtree(
                        key: _keyFor(b.id),
                        child: BillTile(
                          bill: b,
                          // 后台批量改写账本时不接受逐条编辑：
                          // 那会把用户刚改的金额/刚删的记录用旧快照覆盖回去。
                          // 只读模式下 save() 是 no-op，编辑/删除一律置灰，
                          // 避免「界面显示成功、重启后全部消失」的假成功。
                          enabled: !c.busy && !c.readOnly,
                          disabledHint: c.readOnly
                              ? '只读模式：本次修改不会保存'
                              : '正在扫描/同步，完成后再操作',
                          flashing: c.flashId == b.id,
                          compact: narrow,
                          controller: c,
                          onEdit: () => _editBill(b),
                          onRefresh: () => _confirmRefresh([b]),
                          onCopy: () => c.copyImage(b),
                          onDelete: () => _deleteBill(b),
                        ),
                      );
                    },
                  ),
                ),
        ),
        _bottomBar(bills, narrow: narrow),
      ],
    );
  }

  // ---------------------------------------------------------------- 头部动作

  /// 宽模式：四个入口全摆出来（列表页最常用的就这几个）。
  List<Widget> _wideHeaderActions() {
    return [
      HeaderIconButton(
        icon: Icons.restart_alt,
        tooltip: '重新识别全部（含之前没识别出来的）',
        onPressed: c.readOnly ? null : () => c.scan(force: true),
      ),
      _syncButton(),
      // 贴边隐藏开着时才出现：Windows 的 Aero Snap 会把"拖到顶边"变成
      // 最大化，所以贴顶只能点一下，不给入口就等于没有这个功能。
      if (WindowShell.isSupported && c.windowPrefs.edgeHide)
        HeaderIconButton(
          icon: Icons.vertical_align_top,
          tooltip: '贴到屏幕顶部（鼠标离开自动收起）',
          onPressed: () => unawaited(c.snapWindowToTop()),
        ),
      HeaderIconButton(
        icon: Icons.settings_outlined,
        tooltip: '设置',
        onPressed: widget.onOpenSettings,
      ),
    ];
  }

  /// 窄模式：一行只剩 360px，标题和副标题（合计金额）要占掉一半，
  /// 剩下的位置只够两个图标 —— 把「重新识别 / 贴顶」这类低频入口收进「更多」，
  /// 高频的同步和设置仍然一键可达。
  List<Widget> _narrowHeaderActions() {
    return [
      _syncButton(compact: true),
      HeaderIconButton(
        icon: Icons.settings_outlined,
        tooltip: '设置',
        compact: true,
        onPressed: widget.onOpenSettings,
      ),
      HeaderMenuButton(
        compact: true,
        entries: [
          // 只读模式下会写盘的低频入口直接不提供（避免「点了没反应」）
          if (!c.readOnly)
            HeaderMenuEntry(
              icon: Icons.restart_alt,
              label: '重新识别全部',
              onSelected: () => c.scan(force: true),
            ),
          if (WindowShell.isSupported && c.windowPrefs.edgeHide)
            HeaderMenuEntry(
              icon: Icons.vertical_align_top,
              label: '贴到屏幕顶部',
              onSelected: () => unawaited(c.snapWindowToTop()),
            ),
        ],
      ),
    ];
  }

  /// 同步按钮：上次失败时图标直接换成「云断开」，不用等下次弹窗才知道。
  Widget _syncButton({bool compact = false}) {
    return HeaderIconButton(
      icon: c.syncFailed ? Icons.cloud_off_rounded : Icons.sync_rounded,
      tooltip: c.readOnly
          ? '只读模式：先按提示处理数据目录/数据文件后再操作'
          : c.syncFailed
              ? '上次同步失败：${c.store.sync.lastSyncMessage}\n点一下看原因/重试'
              : '立即同步（WebDAV）',
      compact: compact,
      onPressed: c.readOnly ? null : _onSyncPressed,
    );
  }

  /// 点同步：上次失败时先弹说明卡，成功过就直接同步。
  ///
  /// 移动端原来只有一个 `cloud_off` 图标 + tooltip，而 tooltip 要长按才出来，
  /// 等于「同步失败」在手机上没有任何可读的入口；完整消息只写在设置页里，
  /// 而设置页不是首屏。说明卡把「失败原因 + 去设置检查 + 重试」一次给全。
  Future<void> _onSyncPressed() async {
    if (c.readOnly) return;
    if (c.syncFailed) {
      await _showSyncFailureCard();
      return;
    }
    await c.runSync();
  }

  Future<void> _showSyncFailureCard() async {
    final message = c.store.sync.lastSyncMessage;
    final goSettings = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('上次同步失败'),
        content: SizedBox(
          width: 400,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '本机账本没有受影响，修好下面这个问题后重试即可。',
                  style: TextStyle(fontSize: 12.5, height: 1.6),
                ),
                const SizedBox(height: 10),
                SelectableText(
                  message.isEmpty ? '这次失败没有留下原因' : message,
                  style: const TextStyle(fontSize: 12.5, height: 1.6),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('关闭'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('去设置检查'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx, false);
              unawaited(c.runSync());
            },
            child: const Text('重试'),
          ),
        ],
      ),
    );
    if (goSettings == true) widget.onOpenSettings();
  }

  Future<void> _deleteBill(Bill bill) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除这条记录？'),
        content: Text(
          '只会从本应用删除（并同步到其他设备），不会删除相册里的图片。\n\n${bill.name}',
          style: const TextStyle(fontSize: 13, height: 1.6),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(backgroundColor: Palette.red),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) c.removeBill(bill.id);
  }

  Widget _toolbar({required bool narrow}) {
    // 金额没命中时（列表退回全量）把这行提示染成琥珀色：它此刻是唯一的反馈
    final miss = c.query.trim().isNotEmpty && c.queryNote.isNotEmpty;
    final hintText = Text(
      _toolbarHint(),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      textAlign: narrow ? TextAlign.left : TextAlign.right,
      style: TextStyle(
        fontSize: narrow ? 10.5 : 11.5,
        color: miss
            ? Palette.amber
            : Theme.of(context).brightness == Brightness.dark
                ? Palette.darkTextDim
                : Palette.textDim,
      ),
    );
    // B2：没在查询时，这一行代表「最近一次扫描」，点开能看完整摘要。
    // 查询态下同一行显示的是筛选结果，不能做成「点开扫描详情」的按钮。
    final canOpenScan = c.query.trim().isEmpty && c.lastScan.hasResult;
    final hint = canOpenScan
        ? Tooltip(
            message: '点开最近一次扫描的完整结果',
            child: InkWell(
              onTap: () => unawaited(_showScanSummary()),
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
                child: hintText,
              ),
            ),
          )
        : hintText;
    return ContentWidth(
      child: Padding(
        padding: EdgeInsets.fromLTRB(narrow ? 10 : 14, 10, narrow ? 10 : 14, 4),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _searchCtrl,
                    focusNode: _searchFocus,
                    onChanged: _onQueryChanged,
                    onSubmitted: (_) => _locate(),
                    style: const TextStyle(fontSize: 13.5),
                    decoration: InputDecoration(
                      hintText: narrow ? '输入金额定位' : '输入金额定位，如 66 或 66.5',
                      prefixIcon: const Icon(Icons.search, size: 18),
                      suffixIcon: _searchCtrl.text.isEmpty
                          ? null
                          : IconButton(
                              icon: const Icon(Icons.close, size: 16),
                              onPressed: () {
                                _searchCtrl.clear();
                                c.setQuery('');
                              },
                            ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  height: 42,
                  child: FilledButton(
                    onPressed: _locate,
                    style: FilledButton.styleFrom(
                      backgroundColor: Palette.green,
                      padding: EdgeInsets.symmetric(horizontal: narrow ? 12 : 16),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10)),
                    ),
                    child: Text('定位',
                        style: TextStyle(fontSize: narrow ? 12.5 : 13.5)),
                  ),
                ),
              ],
            ),
            SizedBox(height: narrow ? 6 : 8),
            if (narrow) ...[
              // 窄窗口里「四个排序段 + 上次扫描」挤不进一行：让排序独占一行，
              // 提示语挪到下面（它只是补充信息，不该抢排序的位置）。
              SegmentedBar<SortMode>(
                values: SortMode.values,
                labels: SortMode.values.map((e) => e.label).toList(),
                selected: c.sort,
                onChanged: c.setSort,
              ),
              const SizedBox(height: 5),
              Align(alignment: Alignment.centerLeft, child: hint),
            ] else
              Row(
                children: [
                  Expanded(
                    child: SegmentedBar<SortMode>(
                      values: SortMode.values,
                      labels: SortMode.values.map((e) => e.label).toList(),
                      selected: c.sort,
                      onChanged: c.setSort,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Flexible(child: hint),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _bottomBar(List<Bill> visible, {required bool narrow}) {
    final canRefresh = c.source.supportsRefreshDate;
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).brightness == Brightness.dark
            ? Palette.darkCard
            : Palette.card,
        border: Border(
          top: BorderSide(
            color: Theme.of(context).brightness == Brightness.dark
                ? Palette.darkLine
                : Palette.line,
          ),
        ),
      ),
      padding: EdgeInsets.fromLTRB(
          narrow ? 10 : 14, 10, narrow ? 10 : 14, 10 + MediaQuery.of(context).padding.bottom),
      child: ContentWidth(
        child: Row(
          children: [
            Expanded(
              child: ActionButton(
                icon: Icons.folder_open,
                label: narrow ? '导入' : '导入相册',
                enabled: !c.readOnly,
                onPressed: c.addFolder,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: ActionButton(
                icon: c.scanning
                    ? Icons.stop_circle_outlined
                    : Icons.document_scanner_outlined,
                label: narrow
                    ? (c.scanning ? '停止' : '扫描')
                    : (c.scanning ? '停止扫描' : '扫描识别'),
                primary: true,
                // 扫描中同一个按钮变成「停止」；同步 / 刷新日期在跑时只变灰，
                // 别让它跟着转圈（用户会以为是扫描在跑）。只读模式下不可点。
                enabled: c.scanning || (!c.busy && !c.readOnly),
                onPressed: c.scanning ? c.cancelBusy : () => c.scan(force: false),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: ActionButton(
                icon: canRefresh
                    ? Icons.schedule_rounded
                    : Icons.cloud_sync_outlined,
                label: canRefresh ? (narrow ? '刷新' : '刷新日期') : '同步',
                enabled: !c.readOnly,
                onPressed: canRefresh
                    ? () => _confirmRefresh(visible.isEmpty ? c.allBills : visible)
                    : _onSyncPressed,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 编辑金额/备注的对话框结果。
enum _EditKind {
  /// 用户把金额清空了：回到「未识别」。
  cleared,

  /// 合法金额。
  value,
}

class _EditResult {
  const _EditResult(this.kind, this.cents, this.note);
  final _EditKind kind;
  final int? cents;
  final String note;
}

/// 确认金额对话框。
///
/// 做成独立的 StatefulWidget 而不是在页面里 `showDialog` + 外部 controller：
/// `showDialog` 返回时路由的退场动画还没播完，控件仍会读 controller，
/// 在外部 dispose 会直接抛 "A TextEditingController was used after being disposed"。
class _AmountDialog extends StatefulWidget {
  const _AmountDialog({required this.bill, this.noteSuggestions = const []});

  final Bill bill;

  /// 最近用过的备注（当前记录自带的排第一），点一下填入，省得反复手打（B6）。
  final List<String> noteSuggestions;

  @override
  State<_AmountDialog> createState() => _AmountDialogState();
}

class _AmountDialogState extends State<_AmountDialog> {
  late final TextEditingController _amount = TextEditingController(
    text: widget.bill.amountCents == null
        ? ''
        : Bill.formatCents(widget.bill.amountCents!),
  );
  late final TextEditingController _note =
      TextEditingController(text: widget.bill.note);

  /// 非法输入的提示。以前是「关掉对话框再弹 toast」——用户刚敲的数字跟着一起没了。
  String? _error;

  @override
  void dispose() {
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  void _submit() {
    final raw = _amount.text.trim();
    final note = _note.text.trim();
    if (raw.isEmpty) {
      Navigator.pop(context, _EditResult(_EditKind.cleared, null, note));
      return;
    }
    final cents = Bill.parseYuan(raw);
    if (cents == null) {
      // 留在对话框里，把输入还给他改
      setState(() => _error = '金额格式不对：最多 7 位整数 + 2 位小数');
      return;
    }
    Navigator.pop(context, _EditResult(_EditKind.value, cents, note));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('确认金额', style: TextStyle(fontSize: 17)),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _amount,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
              ],
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              decoration: InputDecoration(
                prefixText: '¥ ',
                hintText: '例如 24.50',
                errorText: _error,
              ),
              style: amountStyle(context, size: 19),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 6),
            Text(
              '清空金额 = 撤回这次识别，下次扫描会重新尝试（不是「手工确认为无金额」）。',
              style: TextStyle(fontSize: 11, color: Palette.textDim),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _note,
              decoration: const InputDecoration(hintText: '备注（可选）'),
              style: const TextStyle(fontSize: 13.5),
              onSubmitted: (_) => _submit(),
            ),
            if (widget.noteSuggestions.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '最近用过的备注（点一下填入）',
                style: TextStyle(fontSize: 11, color: Palette.textDim),
              ),
              const SizedBox(height: 4),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 96),
                child: SingleChildScrollView(
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 2,
                    children: [
                      for (final note in widget.noteSuggestions)
                        ActionChip(
                          label: Text(
                            note,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11.5),
                          ),
                          onPressed: () => setState(() {
                            _note.text = note;
                            _note.selection = TextSelection.collapsed(
                              offset: note.length,
                            );
                          }),
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 0,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 10),
            Text(
              widget.bill.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11.5, color: Palette.textDim),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('保存')),
      ],
    );
  }
}
