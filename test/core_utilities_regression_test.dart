import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:navi_personal/models/baseline_deviation_model.dart';
import 'package:navi_personal/models/journal_entry.dart';
import 'package:navi_personal/models/navi_beacon_sample.dart';
import 'package:navi_personal/models/today_state.dart';
import 'package:navi_personal/services/insights_service.dart';
import 'package:navi_personal/services/today_intelligence_service.dart';

void main() {
  late Directory temporary;
  setUpAll(() async {
    temporary = await Directory.systemTemp.createTemp(
      'navi_utilities_synthetic_',
    );
    Hive.init(temporary.path);
    if (!Hive.isAdapterRegistered(0))
      Hive.registerAdapter(JournalEntryAdapter());
  });
  tearDownAll(() async {
    await Hive.close();
    await temporary.delete(recursive: true);
  });

  test(
    'daily aggregation groups time-of-day and excludes unscored entries',
    () async {
      final box = await Hive.openBox<JournalEntry>('synthetic-statistics');
      await box.putAll({
        'a': JournalEntry(
          id: 'a',
          date: DateTime(2026, 1, 1, 8),
          text: 'synthetic',
          sentimentScore: .2,
        ),
        'b': JournalEntry(
          id: 'b',
          date: DateTime(2026, 1, 1, 20),
          text: 'synthetic',
          sentimentScore: .6,
        ),
        'c': JournalEntry(
          id: 'c',
          date: DateTime(2026, 1, 2),
          text: 'synthetic',
        ),
        'd': JournalEntry(
          id: 'd',
          date: DateTime(2026, 1, 3),
          text: 'synthetic',
          sentimentScore: -.4,
        ),
      });
      final averages = InsightsService.dailyAverageSentiment(box);
      expect(averages.length, 2);
      expect(averages[DateTime(2026, 1, 1)], closeTo(.4, .0001));
      expect(averages[DateTime(2026, 1, 3)], -.4);
      expect(averages.containsKey(DateTime(2026, 1, 2)), false);
    },
  );

  test('rolling statistics use chronological windows and stable variance', () {
    final days = {
      DateTime(2026, 1, 4): .5,
      DateTime(2026, 1, 1): .1,
      DateTime(2026, 1, 3): .3,
    };
    expect(
      InsightsService.rollingAverage(days, 2)[DateTime(2026, 1, 4)],
      closeTo(.4, .0001),
    );
    expect(
      InsightsService.rollingVolatility(days, 2)[DateTime(2026, 1, 4)],
      closeTo(.1, .0001),
    );
    expect(
      InsightsService.rollingMomentum(days, 2)[DateTime(2026, 1, 4)],
      closeTo(.2, .0001),
    );
    expect(InsightsService.rollingVolatility(days, 1).values, everyElement(0));
  });

  test('empty histories remain empty, not synthetic neutral observations', () {
    expect(InsightsService.rollingAverage({}, 7), isEmpty);
    expect(InsightsService.rollingMomentum({}, 7), isEmpty);
    expect(InsightsService.rollingVolatility({}, 7), isEmpty);
  });

  test('zero baseline variance is safe and does not claim an anomaly', () {
    final baseline = BaselineDeviationModel.evaluate(
      today: .8,
      rollingMean: .2,
      rollingStd: 0,
    );
    expect(baseline.zScore, 0);
    expect(baseline.isAnomalous, false);
    expect(baseline.explanation, isNotEmpty);
  });

  for (final direction in [-1.0, 1.0]) {
    test('large baseline deviations in direction $direction are flagged', () {
      final result = BaselineDeviationModel.evaluate(
        today: .8 * direction,
        rollingMean: 0,
        rollingStd: .1,
      );
      expect(result.zScore, closeTo(8 * direction, .0001));
      expect(result.isAnomalous, true);
    });
  }

  final cases = [
    (
      mean: .4,
      volatility: .1,
      momentum: 0.0,
      state: TodayMoodTrend.stablePositive,
    ),
    (
      mean: -.4,
      volatility: .1,
      momentum: 0.0,
      state: TodayMoodTrend.stableNegative,
    ),
    (
      mean: 0.0,
      volatility: .1,
      momentum: 0.0,
      state: TodayMoodTrend.stableNeutral,
    ),
    (mean: 0.0, volatility: .1, momentum: .2, state: TodayMoodTrend.improving),
    (mean: 0.0, volatility: .1, momentum: -.2, state: TodayMoodTrend.declining),
    (mean: .4, volatility: .4, momentum: .2, state: TodayMoodTrend.volatile),
  ];
  for (final item in cases) {
    test(
      'today state ${item.state.name} and explanation remain consistent',
      () {
        expect(
          TodayIntelligenceService.classify(
            today: item.mean,
            rollingAvg: item.mean,
            volatility: item.volatility,
            momentum: item.momentum,
          ),
          item.state,
        );
        expect(TodayIntelligenceService.insightText(item.state), isNotEmpty);
      },
    );
  }

  test(
    'BLE payload aliases retain readings and deterministic per-device identity',
    () {
      final fixture = {
        'captured_at': '2026-01-01T12:00:00Z',
        'hr': '65',
        'temp': '36.7',
        'sourceDeviceId': 'synthetic-device-a',
        'activity': 'walking',
      };
      final first = NaviBeaconSample.fromJson(fixture);
      final same = NaviBeaconSample.fromJson(fixture);
      final other = NaviBeaconSample.fromJson({
        ...fixture,
        'sourceDeviceId': 'synthetic-device-b',
      });
      expect(first.heartRate, 65);
      expect(first.temperatureC, 36.7);
      expect(first.id, same.id);
      expect(first.id, isNot(other.id));
      expect(NaviBeaconSample.fromJson(first.toJson()).id, first.id);
    },
  );
}
