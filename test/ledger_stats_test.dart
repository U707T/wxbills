import 'package:flutter_test/flutter_test.dart';
import 'package:wxbills/src/model/bill.dart';
import 'package:wxbills/src/model/ledger_stats.dart';

Bill bill(
  String id, {
  int? cents,
  int fileModified = 0,
  int importedAt = 0,
  bool deleted = false,
  double confidence = 0.9,
}) => Bill(
  id: id,
  name: '$id.png',
  path: '/album/$id.png',
  amountCents: cents,
  confidence: confidence,
  manual: false,
  fileModified: fileModified,
  importedAt: importedAt,
  updatedAt: importedAt,
  deleted: deleted,
);

/// 本地时区里某年某月的毫秒时间戳（避免用 UTC 字面量导致月份漂移）。
int at(int year, int month, int day, [int hour = 12]) =>
    DateTime(year, month, day, hour).millisecondsSinceEpoch;

void main() {
  group('LedgerRange', () {
    test('全部区间包含任何时间（包括 0）', () {
      const all = LedgerRange.all();
      expect(all.isAll, isTrue);
      expect(all.contains(0), isTrue);
      expect(all.contains(at(2026, 12, 6)), isTrue);
      expect(all.label, '全部');
    });

    test('按本地年月归类，跨年边界正确', () {
      final dec = LedgerRange.month(2026, 12);
      expect(dec.contains(at(2026, 12, 1, 0)), isTrue);
      expect(dec.contains(at(2026, 12, 31, 23)), isTrue);
      expect(dec.contains(at(2026, 11, 30, 23)), isFalse);
      expect(dec.contains(at(2027, 1, 1, 0)), isFalse);
      expect(dec.contains(0), isFalse, reason: '没有时间不该归入某个月');
      expect(dec.label, '2026年12月');
    });

    test('上一月 / 下一月跨年进位', () {
      expect(
        const LedgerRange.month(2026, 12).step(1),
        const LedgerRange.month(2027, 1),
      );
      expect(
        const LedgerRange.month(2026, 1).step(-1),
        const LedgerRange.month(2025, 12),
      );
      // 全部是「不参与翻页」的哨兵：翻月前先跳到本月（见 AppController.stepRange）
      expect(const LedgerRange.all().step(1).isAll, isTrue);
    });

    test('相等性可做缓存键', () {
      expect(const LedgerRange.month(2026, 12), const LedgerRange.month(2026, 12));
      expect(
        const LedgerRange.month(2026, 12).hashCode,
        const LedgerRange.month(2026, 12).hashCode,
      );
      expect(
        const LedgerRange.month(2026, 12) == const LedgerRange.month(2026, 11),
        isFalse,
      );
    });

    test('current 以传入时间为准（便于测试）', () {
      expect(LedgerRange.current(DateTime(2026, 3, 9)), const LedgerRange.month(2026, 3));
    });
  });

  group('LedgerStats', () {
    test('只统计区间内、未删除的记录；未识别单独计数', () {
      final bills = [
        bill('a', cents: 1000, fileModified: at(2026, 12, 1)),
        bill('b', cents: 2500, fileModified: at(2026, 12, 20)),
        bill('c', cents: null, fileModified: at(2026, 12, 5)),
        bill('d', cents: 9999, fileModified: at(2026, 11, 30)),
        bill('e', cents: 500, fileModified: at(2026, 12, 8), deleted: true),
      ];
      final stats = LedgerStats.of(bills, const LedgerRange.month(2026, 12));
      expect(stats.count, 3);
      expect(stats.sumCents, 3500);
      expect(stats.unrecognized, 1);
    });

    test('文件时间为 0 时退回入库时间（远端记录 / 老数据）', () {
      final bills = [
        bill('a', cents: 100, fileModified: 0, importedAt: at(2026, 12, 3)),
        bill('b', cents: 200, fileModified: 0, importedAt: at(2026, 11, 3)),
      ];
      final stats = LedgerStats.of(bills, const LedgerRange.month(2026, 12));
      expect(stats.count, 1, reason: '否则这些记录在月度视图里会凭空消失');
      expect(stats.sumCents, 100);
    });

    test('全部区间 = 全部未删除记录', () {
      final stats = LedgerStats.of(
        [bill('a', cents: 100), bill('b', cents: null)],
        const LedgerRange.all(),
      );
      expect(stats.count, 2);
      expect(stats.sumCents, 100);
      expect(stats.unrecognized, 1);
    });

    test('待核对条数也按区间统计（与标题栏/列表同口径）', () {
      final bills = [
        bill('a', cents: 1000, fileModified: at(2026, 12, 2), confidence: 0.5),
        bill('b', cents: 2000, fileModified: at(2026, 12, 3), confidence: 0.5),
        bill('c', cents: 3000, fileModified: at(2026, 11, 3), confidence: 0.5),
        bill('d', cents: 4000, fileModified: at(2026, 12, 4)),
      ];
      final dec = LedgerStats.of(bills, const LedgerRange.month(2026, 12));
      expect(dec.count, 3);
      expect(dec.review, 2, reason: '切到某月后「待核对」不能还是整本账的数字');
      final all = LedgerStats.of(bills, const LedgerRange.all());
      expect(all.review, 3);
      expect(all.count, 4);
    });

    test('describe：千分位 + 未识别提示', () {
      expect(const LedgerStats().describe(), '0 笔 · ¥0');
      expect(
        const LedgerStats(count: 3, sumCents: 123456700).describe(),
        '3 笔 · ¥1,234,567',
      );
      expect(
        const LedgerStats(count: 2, sumCents: 123450).describe(),
        '2 笔 · ¥1,234.50',
      );
      expect(
        const LedgerStats(count: 3, sumCents: 100, unrecognized: 2).describe(),
        '3 笔 · ¥1 · 2 张未识别',
      );
    });
  });
}
