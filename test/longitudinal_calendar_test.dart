import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:navi_personal/models/insight_trend.dart';
import 'package:navi_personal/widgets/longitudinal_line_graph.dart';

void main() {
  testWidgets(
    'existing graphs keep calendar gaps instead of compressing rows',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LongitudinalLineGraph(
              trends: [
                InsightTrend(date: '2026-01-04', mood: .5, state: 'Unknown'),
                InsightTrend(date: '2026-01-01', mood: 0, state: 'Unknown'),
              ],
              selector: (t) => t.mood,
              title: 'Fixture',
            ),
          ),
        ),
      );
      final chart = tester.widget<LineChart>(find.byType(LineChart));
      expect(chart.data.maxX, 3);
      final points = chart.data.lineBarsData.single.spots;
      expect(points.first, const FlSpot(0, 0));
      expect(points[1], FlSpot.nullSpot);
      expect(points.last, const FlSpot(3, .5));
    },
  );
}
