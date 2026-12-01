import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:hive/hive.dart';
import 'package:navi_personal/models/journal_entry.dart';
import 'package:navi_personal/models/audio_entry.dart';
import 'package:navi_personal/models/keyboard_session_entry.dart';
import 'package:navi_personal/services/data_service.dart';
import 'package:navi_personal/widgets/daily_signal_overview.dart';

class FixtureData extends DataService {
  final Box<JournalEntry> journal;
  final Box<AudioEntry> audio;
  final Box<KeyboardSessionEntry> keyboard;
  FixtureData(this.journal, this.audio, this.keyboard);
  @override
  Future<Box<JournalEntry>> getJournalBox() async => journal;
  @override
  Future<Box<AudioEntry>> getAudioBox({bool syncCloud = true}) async => audio;
  @override
  Future<Box<KeyboardSessionEntry>> getKeyboardSessionBox({
    bool syncCloud = true,
  }) async => keyboard;
  @override
  Future<List<Map<String, dynamic>>> localForecastHistory() async => [
    {
      'receivedAt': '2026-01-01T12:00:00',
      'targetDate': '2026-01-02',
      'horizon': 1,
      'score': .2,
    },
    {
      'receivedAt': '2025-12-28T12:00:00',
      'targetDate': '2026-01-04',
      'horizon': 7,
      'score': -.4,
      'coverageVerified': true,
      'modalities': ['journal', 'biometric'],
      'modelVersion': 'fixture-h7',
    },
    {
      'receivedAt': '2026-01-03T12:00:00',
      'targetDate': '2026-01-02',
      'horizon': 1,
      'score': .9,
    },
  ];
}

void main() {
  testWidgets('calendar gaps preserved and late forecasts excluded', (
    tester,
  ) async {
    late Directory dir;
    late Box<JournalEntry> j;
    late Box<AudioEntry> a;
    late Box<KeyboardSessionEntry> k;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('navi-chart');
      Hive.init(dir.path);
      Hive.registerAdapter(JournalEntryAdapter());
      Hive.registerAdapter(AudioEntryAdapter());
      Hive.registerAdapter(KeyboardSessionEntryAdapter());
      j = await Hive.openBox<JournalEntry>('j');
      a = await Hive.openBox<AudioEntry>('a');
      k = await Hive.openBox<KeyboardSessionEntry>('k');
      await j.put(
        '1',
        JournalEntry(
          id: '1',
          date: DateTime(2026, 1, 1),
          text: 'private',
          sentimentScore: 0,
        ),
      );
      await j.put(
        '2',
        JournalEntry(
          id: '2',
          date: DateTime(2026, 1, 4),
          text: 'private',
          sentimentScore: .5,
        ),
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: DailySignalOverview(dataService: FixtureData(j, a, k)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButton<int>).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('All history').last);
    await tester.pumpAndSettle();
    final chart = tester.widget<LineChart>(find.byType(LineChart));
    expect(chart.data.lineBarsData[0].spots.map((p) => p.x).toList(), [0, 3]);
    expect(chart.data.lineBarsData[0].spots.first.y, 0);
    expect(chart.data.lineBarsData[1].spots.single.y, .2);
    await tester.tap(find.byKey(const ValueKey('forecast-horizon')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('7-day forecast').last);
    await tester.pumpAndSettle();
    final sevenDay = tester.widget<LineChart>(find.byType(LineChart));
    expect(sevenDay.data.lineBarsData[1].spots.single.y, -.4);
    expect(find.text('journal, biometric'), findsOneWidget);
    expect(find.text('fixture-h7'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      await j.close();
      await a.close();
      await k.close();
      await dir.delete(recursive: true);
    });
  });
}
