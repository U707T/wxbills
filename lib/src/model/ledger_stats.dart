import 'bill.dart';

/// 统计/筛选用的时间区间。
///
/// 只支持「全部」和「某年某月」两种：记账核对的单位就是月，
/// 区间太自由反而会把「上一月 / 下一月 / 全部」这条最常用的路径做复杂。
///
/// **口径**：按图片的**文件时间**（[Bill.fileModified]，即原图时间）归月，
/// 不是入库时间 [Bill.importedAt]。列表本来就按文件时间排序，用同一个字段
/// 才不会出现「列表里看着是这个月的，统计里算到上个月」。文件时间拿不到
/// （远端记录、老数据为 0）时退回入库时间，避免这些记录在月度视图里凭空消失。
class LedgerRange {
  /// 全部记录。
  const LedgerRange.all() : year = 0, month = 0;

  /// 某年某月（[month] 为 1–12）。
  const LedgerRange.month(this.year, this.month);

  final int year;
  final int month;

  bool get isAll => year == 0;

  /// 这条记录归入哪个区间。
  bool contains(int timeMs) {
    if (isAll) return true;
    if (timeMs <= 0) return false;
    final d = DateTime.fromMillisecondsSinceEpoch(timeMs);
    return d.year == year && d.month == month;
  }

  /// 上一个月 / 下一个月（跨年自动进位）。
  LedgerRange step(int delta) {
    if (isAll) return this;
    final base = DateTime(year, month + delta);
    return LedgerRange.month(base.year, base.month);
  }

  /// 当前自然月。
  static LedgerRange current([DateTime? now]) {
    final d = now ?? DateTime.now();
    return LedgerRange.month(d.year, d.month);
  }

  /// 区间展示名：`全部` / `2026年12月`。
  String get label => isAll ? '全部' : '$year年$month月';

  /// 统计条上的一句话（如 `2026年12月`）。
  @override
  String toString() => label;

  @override
  bool operator ==(Object other) =>
      other is LedgerRange && other.year == year && other.month == month;

  @override
  int get hashCode => Object.hash(year, month);
}

/// 一个区间内的统计结果（纯值对象，便于单测）。
class LedgerStats {
  const LedgerStats({
    this.count = 0,
    this.sumCents = 0,
    this.unrecognized = 0,
    this.review = 0,
  });

  /// 区间内未删除的记录数。
  final int count;

  /// 区间内有金额记录的合计（分）。
  final int sumCents;

  /// 区间内还没识别出金额的记录数。
  ///
  /// 必须单独计数：合计只加有金额的记录，不说清楚「还有 N 张没识别」，
  /// 用户会把偏低的合计误读成「少记了一笔」。
  final int unrecognized;

  /// 区间内需要人工核对的记录数（置信度偏低的自动识别结果）。
  ///
  /// 和 [count]/[sumCents] 同源同口径：标题栏用这份统计，切到某个月时
  /// 「待核对」也必须只剩这个月的条数，不能还是整本账的数字。
  final int review;

  static const LedgerStats empty = LedgerStats();

  /// 记录归入哪个时间（见 [LedgerRange] 的口径说明）。
  static int ledgerTimeOf(Bill bill) =>
      bill.fileModified > 0 ? bill.fileModified : bill.importedAt;

  static LedgerStats of(Iterable<Bill> bills, LedgerRange range) {
    var count = 0;
    var sum = 0;
    var unrecognized = 0;
    var review = 0;
    for (final b in bills) {
      if (b.deleted) continue;
      if (!range.contains(ledgerTimeOf(b))) continue;
      count++;
      final cents = b.amountCents;
      if (cents == null) {
        unrecognized++;
      } else {
        sum += cents;
      }
      if (b.needsReview) review++;
    }
    return LedgerStats(
      count: count,
      sumCents: sum,
      unrecognized: unrecognized,
      review: review,
    );
  }

  /// 一句话展示：`12 笔 · ¥1,234.5`，未识别时补 `· 2 张未识别`。
  String describe() {
    final buf = StringBuffer('$count 笔 · ¥${_grouped(sumCents)}');
    if (unrecognized > 0) buf.write(' · $unrecognized 张未识别');
    return buf.toString();
  }

  /// 金额千分位（统计条上金额比列表大，加分隔符更好读）。
  static String _grouped(int cents) {
    final text = Bill.formatCents(cents);
    final dot = text.indexOf('.');
    final intPart = dot < 0 ? text : text.substring(0, dot);
    final frac = dot < 0 ? '' : text.substring(dot);
    final neg = intPart.startsWith('-');
    final digits = neg ? intPart.substring(1) : intPart;
    final buf = StringBuffer();
    for (var i = 0; i < digits.length; i++) {
      if (i > 0 && (digits.length - i) % 3 == 0) buf.write(',');
      buf.write(digits[i]);
    }
    return '${neg ? '-' : ''}$buf$frac';
  }
}
