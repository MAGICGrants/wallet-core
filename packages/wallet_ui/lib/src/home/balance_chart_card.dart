import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';

import '../design/brand.dart';
import '../design/section_header.dart';
import '../wallet/format.dart';
import 'home_card.dart';

/// A balance from [at] on, until the next step: [at] is the position across
/// the chart, 0 at its left edge and 1 now.
typedef ChartStep = ({double at, double value});

/// One line on the balance chart: a coin's balance as steps, oldest first.
class BalanceSeries {
  /// The legend's text, the coin amount now: "12.4837 XMR".
  final String label;
  final Color color;
  final List<ChartStep> points;

  /// The change over the window: "+5.1 XMR".
  final String change;

  /// Whether the balance went up; an increase is shown in the success colour.
  final bool up;

  /// How the line is dashed, so the coins stay apart without relying on colour
  /// alone: (on, off, on, off…), or null for a solid one. The coin's own, so it
  /// keeps it whatever else is on the chart.
  final List<double>? dash;

  const BalanceSeries({
    required this.label,
    required this.color,
    required this.points,
    required this.change,
    required this.up,
    this.dash,
  });
}

/// From this width the legend sits beside the chart rather than under it.
const _sideLegendWidth = 520.0;

/// "Balance": each coin's balance over the window, drawn from its own
/// zero so the shape is honest. With one coin the change sits in the title row;
/// with several, each coin gets a legend row with its amount and change.
class BalanceChartCard extends StatelessWidget {
  final String title;

  /// Right of the title: the one coin's change.
  final String? note;
  final List<BalanceSeries> series;

  /// The first day the lines show.
  final DateTime start;
  final String endLabel;

  /// Shown in place of the chart while there is nothing to draw yet.
  final String? emptyText;

  const BalanceChartCard({
    super.key,
    required this.title,
    required this.series,
    required this.start,
    required this.endLabel,
    this.note,
    this.emptyText,
  });

  @override
  Widget build(BuildContext context) {
    final single = series.length == 1;
    final noteStyle = homeMonoCaption.copyWith(
      color: single && series.first.up ? BrandColors.success : null,
    );
    return HomeCard(
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              // Its own node: in a list, a heading that is not one takes in
              // the text around it.
              child: Semantics(
                container: true,
                child: SectionHeader(
                  label: title,
                  icon: HeadingIcons.balance,
                  padding: EdgeInsets.zero,
                ),
              ),
            ),
            if (note != null) Semantics(container: true, child: Text(note!, style: noteStyle)),
          ],
        ),
        if (emptyText != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(emptyText!, style: BrandText.bodyMuted.copyWith(fontSize: 13)),
          )
        else ...[
          LayoutBuilder(
            builder: (context, constraints) {
              final chart = Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [
                  Semantics(
                    container: true,
                    label: [for (final s in series) '${s.label} ${s.change}'].join(', '),
                    child: SizedBox(
                      height: 96,
                      width: double.infinity,
                      child: CustomPaint(painter: _BalanceChartPainter(series)),
                    ),
                  ),
                  // The window's ends read together, after the chart.
                  MergeSemantics(
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          formatDayMonth(start, locale: dateLocaleOf(context)),
                          style: homeCaption.copyWith(fontSize: 12),
                        ),
                        Text(endLabel, style: homeCaption.copyWith(fontSize: 12)),
                      ],
                    ),
                  ),
                ],
              );
              if (single) return chart;
              final legend = Column(
                spacing: 4,
                children: [for (final s in series) _LegendRow(series: s)],
              );
              // Wide enough (desktop): the legend beside the lines.
              if (constraints.maxWidth >= _sideLegendWidth) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(flex: 2, child: chart),
                    const SizedBox(width: 28),
                    Expanded(child: legend),
                  ],
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [
                  chart,
                  Container(
                    padding: const EdgeInsets.only(top: 14),
                    decoration: BoxDecoration(
                      border: Border(top: BorderSide(color: BrandColors.hairline)),
                    ),
                    child: legend,
                  ),
                ],
              );
            },
          ),
        ],
      ],
    );
  }
}

class _LegendRow extends StatelessWidget {
  final BalanceSeries series;

  const _LegendRow({required this.series});

  @override
  Widget build(BuildContext context) {
    final mono = BrandText.amount.copyWith(fontWeight: FontWeight.w400);
    // The amount and its change read as one.
    return MergeSemantics(
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 24),
        child: Row(
          children: [
            SizedBox(
              width: 22,
              height: 8,
              child: CustomPaint(painter: _SwatchPainter(series.color, series.dash)),
            ),
            const SizedBox(width: 10),
            // A long amount's change goes under it rather than squeeze it.
            Expanded(
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                spacing: 10,
                children: [
                  Text(series.label, style: mono),
                  Text(
                    series.change,
                    style: mono.copyWith(color: series.up ? BrandColors.success : BrandColors.ink),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Strokes [path] with [dash] (on, off, on, off…), or solid when null.
void _strokeDashed(Canvas canvas, Path path, Paint paint, List<double>? dash) {
  if (dash == null) {
    canvas.drawPath(path, paint);
    return;
  }
  for (final PathMetric metric in path.computeMetrics()) {
    var distance = 0.0;
    var i = 0;
    while (distance < metric.length) {
      final len = dash[i % dash.length];
      if (i.isEven) {
        canvas.drawPath(metric.extractPath(distance, distance + len), paint);
      }
      distance += len;
      i++;
    }
  }
}

class _BalanceChartPainter extends CustomPainter {
  final List<BalanceSeries> series;

  _BalanceChartPainter(this.series);

  @override
  void paint(Canvas canvas, Size size) {
    const inset = 2.0;
    final w = size.width - inset * 2;
    final h = size.height - inset * 2;

    for (var s = 0; s < series.length; s++) {
      final points = series[s].points;
      if (points.isEmpty) continue;
      final top = points.map((p) => p.value).reduce(math.max);
      double x(double at) => inset + w * at;
      // Each line on its own zero-based scale: the balances differ by orders
      // of magnitude between coins, and the shape is what the chart is for.
      double y(double value) => inset + h - (top > 0 ? h * (value / top) : 0);
      // A balance holds until a transaction changes it: flat, then straight up
      // or down where it did.
      final path = Path()..moveTo(x(points.first.at), y(points.first.value));
      for (var i = 1; i < points.length; i++) {
        path
          ..lineTo(x(points[i].at), y(points[i - 1].value))
          ..lineTo(x(points[i].at), y(points[i].value));
      }
      path.lineTo(x(1), y(points.last.value));
      final paint = Paint()
        ..color = series[s].color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;
      _strokeDashed(canvas, path, paint, series.length == 1 ? null : series[s].dash);
    }
  }

  @override
  bool shouldRepaint(_BalanceChartPainter old) => !identical(old.series, series);
}

class _SwatchPainter extends CustomPainter {
  final Color color;
  final List<double>? dash;

  _SwatchPainter(this.color, this.dash);

  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height / 2;
    final path = Path()
      ..moveTo(1, y)
      ..lineTo(size.width - 1, y);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;
    _strokeDashed(canvas, path, paint, dash);
  }

  @override
  bool shouldRepaint(_SwatchPainter old) => old.color != color || old.dash != dash;
}
