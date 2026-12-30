import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ui/wallet_ui.dart';

void main() {
  int at(int y, int m, int d, [int h = 12]) => DateTime(y, m, d, h).millisecondsSinceEpoch ~/ 1000;
  final now = DateTime(2026, 12, 28);

  /// Each row as "2025" for a year, or its item with "D" where it starts a day
  /// and "M" where it starts a month.
  List<String> rows(List<int> items) => [
    for (final row in txTimelineRows(items, (t) => t, now: now))
      switch (row) {
        TxYearRow() => '${row.year}',
        TxItemRow() =>
          '${items.indexOf(row.item)}'
              '${row.startsDay ? 'D' : ''}${row.startsMonth ? 'M' : ''}',
      },
  ];

  test('the first of each day starts it, the newest of each month the month', () {
    expect(rows([at(2026, 12, 28, 15), at(2026, 12, 28, 9), at(2026, 12, 7), at(2026, 11, 30)]), [
      '0DM',
      '1',
      '2D',
      '3DM',
    ]);
  });

  test('a row before the newest of each earlier year, none for this one', () {
    expect(rows([at(2026, 1, 2), at(2025, 12, 31), at(2025, 12, 31, 1), at(2023, 12, 31)]), [
      '0DM',
      '2025',
      '1DM',
      '2',
      '2023',
      '3DM',
    ]);
    expect(rows([at(2025, 6, 1)]), ['2025', '0DM'], reason: 'nothing this year');
  });

  test('the same month of another year starts it again', () {
    expect(rows([at(2026, 12, 5), at(2025, 12, 5)]), ['0DM', '2025', '1DM']);
  });

  test('one without a time starts no day, and no year of its own', () {
    expect(rows([0, at(2026, 12, 5)]), ['0', '1DM']);
    expect(rows([at(2026, 12, 5), 0]), ['0DM', '1']);
  });

  test('nothing in, nothing out', () => expect(rows([]), isEmpty));
}
