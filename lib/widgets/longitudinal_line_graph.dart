import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../models/insight_trend.dart';

class LongitudinalLineGraph extends StatelessWidget {
  final List<InsightTrend> trends;
  final double? Function(InsightTrend) selector;
  final String title;
  final Color color;
  final double? minY;
  final double? maxY;
  final String? yAxisLabel;

  const LongitudinalLineGraph({
    super.key,
    required this.trends,
    required this.selector,
    required this.title,
    this.color = Colors.blue,
    this.minY,
    this.maxY,
    this.yAxisLabel,
  });

  @override
  Widget build(BuildContext context) {
    final points = <FlSpot>[];
    double? ordinal(String value) {
      final d = DateTime.tryParse(value);
      return d == null
          ? null
          : DateTime.utc(d.year, d.month, d.day).millisecondsSinceEpoch /
                86400000;
    }

    final dates =
        trends.map((t) => ordinal(t.date)).whereType<double>().toList()..sort();
    final start = dates.isEmpty ? 0.0 : dates.first;
    final span = dates.length < 2
        ? 1.0
        : (dates.last - start).clamp(1.0, double.infinity);
    double? previous;
    final ordered = trends.toList()..sort((a, b) => a.date.compareTo(b.date));
    for (final trend in ordered) {
      final date = ordinal(trend.date);
      final value = selector(trend);
      if (date == null || value == null || !value.isFinite) {
        points.add(FlSpot.nullSpot);
        continue;
      }
      if (previous != null && date - previous > 1) points.add(FlSpot.nullSpot);
      points.add(FlSpot(date - start, value));
      previous = date;
    }

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 10),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            Text(title, style: const TextStyle(fontSize: 16)),
            const SizedBox(height: 12),
            SizedBox(
              height: 200,
              child: LineChart(
                LineChartData(
                  minX: 0,
                  maxX: span,
                  minY: minY,
                  maxY: maxY,
                  lineBarsData: [
                    LineChartBarData(
                      spots: points,
                      isCurved: false,
                      color: color,
                      dotData: FlDotData(show: false),
                    ),
                  ],
                  gridData: FlGridData(show: true),
                  titlesData: FlTitlesData(
                    leftTitles: AxisTitles(
                      axisNameWidget: yAxisLabel != null
                          ? Text(yAxisLabel!, style: TextStyle(fontSize: 12))
                          : null,
                      sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 40,
                        interval: null,
                      ),
                    ),
                    bottomTitles: AxisTitles(
                      sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 30,
                        interval: (span / 6).ceil().clamp(1, 36500).toDouble(),
                        getTitlesWidget: (value, meta) {
                          final date = DateTime.fromMillisecondsSinceEpoch(
                            ((start + value) * 86400000).round(),
                            isUtc: true,
                          );
                          return Text(
                            DateFormat('MM/dd').format(date),
                            style: const TextStyle(fontSize: 10),
                          );
                        },
                      ),
                    ),
                    rightTitles: AxisTitles(
                      sideTitles: SideTitles(showTitles: false),
                    ),
                    topTitles: AxisTitles(
                      sideTitles: SideTitles(showTitles: false),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
