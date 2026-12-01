import 'package:flutter/material.dart';
import 'package:fl_chart/fl_chart.dart';
import '../services/data_service.dart';

/// Daily observations and previously received predictions, never reconstructed history.
class DailySignalOverview extends StatefulWidget {
  final DataService dataService;
  const DailySignalOverview({super.key, required this.dataService});
  @override
  State<DailySignalOverview> createState() => _DailySignalOverviewState();
}

class _DailySignalOverviewState extends State<DailySignalOverview> {
  late Future<List<Map<String, dynamic>>> _future = _load();
  int _days = 30;
  int _horizon = 1;
  String day(DateTime value) =>
      '${value.year.toString().padLeft(4, '0')}-${value.month.toString().padLeft(2, '0')}-${value.day.toString().padLeft(2, '0')}';

  Future<List<Map<String, dynamic>>> _load() async {
    final horizon = _horizon;
    final journal = await widget.dataService.getJournalBox();
    final audio = await widget.dataService.getAudioBox(syncCloud: false);
    final keyboard = await widget.dataService.getKeyboardSessionBox(
      syncCloud: false,
    );
    final forecasts = await widget.dataService.localForecastHistory();
    final rows = <String, Map<String, dynamic>>{};
    Map<String, dynamic> row(String key) => rows.putIfAbsent(
      key,
      () => {'date': key, 'scores': <double>[], 'audio': 0, 'keyboard': 0},
    );
    for (final entry in journal.values) {
      final score = entry.sentimentScore;
      if (score != null && score.isFinite && score >= -1 && score <= 1) {
        (row(day(entry.date))['scores'] as List<double>).add(score);
      }
    }
    for (final entry in audio.values) {
      final r = row(day(entry.date));
      r['audio'] = (r['audio'] as int) + 1;
    }
    for (final entry in keyboard.values) {
      final r = row(day(entry.startedAt));
      r['keyboard'] = (r['keyboard'] as int) + 1;
    }
    forecasts.sort(
      (a, b) =>
          (a['receivedAt'] as String).compareTo(b['receivedAt'] as String),
    );
    for (final forecast in forecasts) {
      // Never mix horizons in a comparison series.
      if (forecast['horizon'] != horizon) continue;
      final target = DateTime.tryParse(
        forecast['targetDate']?.toString() ?? '',
      );
      final issued = DateTime.tryParse(
        forecast['receivedAt']?.toString() ?? '',
      );
      final score = forecast['score'];
      if (target == null ||
          issued == null ||
          !issued.isBefore(target) ||
          score is! num ||
          !score.isFinite ||
          score < -1 ||
          score > 1) {
        continue;
      }
      final r = row(day(target));
      r['forecast'] = score.toDouble();
      r['inputs'] =
          forecast['coverageVerified'] == true && forecast['modalities'] is List
          ? (forecast['modalities'] as List).whereType<String>().join(', ')
          : 'Unknown (older snapshot)';
      r['model'] = forecast['modelVersion']?.toString() ?? 'Unknown';
    }
    final result = rows.values.toList()
      ..sort((a, b) => (a['date'] as String).compareTo(b['date'] as String));
    for (final r in result) {
      final scores = r['scores'] as List<double>;
      r['observed'] = scores.isEmpty
          ? null
          : scores.reduce((a, b) => a + b) / scores.length;
    }
    return result;
  }

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Daily sentiment and input coverage',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const Text(
            'Observed journal sentiment and saved experimental forecasts (−1 to +1). These are not a validated overall mood score.',
          ),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12,
            children: [
              DropdownButton<int>(
                value: _days,
                items: [7, 30, 90, 0]
                    .map(
                      (n) => DropdownMenuItem(
                        value: n,
                        child: Text(
                          n == 0 ? 'All history' : '$n calendar days',
                        ),
                      ),
                    )
                    .toList(),
                onChanged: (n) {
                  if (n != null) setState(() => _days = n);
                },
              ),
              DropdownButton<int>(
                key: const ValueKey('forecast-horizon'),
                value: _horizon,
                items: [1, 3, 7, 14]
                    .map(
                      (h) => DropdownMenuItem(
                        value: h,
                        child: Text('$h-day forecast'),
                      ),
                    )
                    .toList(),
                onChanged: (h) {
                  if (h != null) {
                    setState(() {
                      _horizon = h;
                      _future = _load();
                    });
                  }
                },
              ),
              IconButton(
                tooltip: 'Refresh local overview',
                onPressed: () => setState(() => _future = _load()),
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          FutureBuilder<List<Map<String, dynamic>>>(
            future: _future,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return const Text(
                  'Local overview unavailable. Try refreshing.',
                );
              }
              if (!snapshot.hasData) return const LinearProgressIndicator();
              final now = DateTime.now();
              final cutoff = DateTime(
                now.year,
                now.month,
                now.day - (_days - 1),
              );
              final rows = snapshot.data!
                  .where(
                    (r) =>
                        _days == 0 ||
                        !DateTime.parse(r['date']).isBefore(cutoff),
                  )
                  .toList();
              if (rows.isEmpty) {
                return const Text('No local records in this calendar window.');
              }
              // UTC ordinals preserve calendar spacing across daylight-saving transitions.
              double ordinal(String date) {
                final d = DateTime.parse(date);
                return DateTime.utc(
                      d.year,
                      d.month,
                      d.day,
                    ).millisecondsSinceEpoch /
                    86400000;
              }

              final first = ordinal(rows.first['date']);
              final last = ordinal(rows.last['date']);
              List<FlSpot> points(String field) => rows
                  .where((r) => r[field] != null)
                  .map(
                    (r) => FlSpot(
                      ordinal(r['date']) - first,
                      (r[field] as num).toDouble(),
                    ),
                  )
                  .toList();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Green: observed • Orange: saved forecast'),
                  SizedBox(
                    height: 220,
                    child: LineChart(
                      LineChartData(
                        minX: 0,
                        maxX: last == first ? 1 : last - first,
                        minY: -1,
                        maxY: 1,
                        lineBarsData: [
                          for (final series in [
                            ('observed', Colors.green),
                            ('forecast', Colors.orange),
                          ])
                            LineChartBarData(
                              spots: points(series.$1),
                              isCurved: false,
                              barWidth: 0,
                              color: series.$2,
                              dotData: const FlDotData(show: true),
                            ),
                        ],
                        titlesData: FlTitlesData(
                          topTitles: const AxisTitles(
                            sideTitles: SideTitles(showTitles: false),
                          ),
                          rightTitles: const AxisTitles(
                            sideTitles: SideTitles(showTitles: false),
                          ),
                          bottomTitles: AxisTitles(
                            sideTitles: SideTitles(
                              showTitles: true,
                              reservedSize: 30,
                              interval: ((last - first) / 4)
                                  .ceil()
                                  .clamp(1, 36500)
                                  .toDouble(),
                              getTitlesWidget: (v, m) {
                                final d = DateTime.fromMillisecondsSinceEpoch(
                                  ((first + v) * 86400000).round(),
                                  isUtc: true,
                                );
                                return Text(
                                  '${d.month}/${d.day}',
                                  style: const TextStyle(fontSize: 10),
                                );
                              },
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const Text(
                    'Forecast history starts with this update; the latest saved forecast for the selected horizon per target date is shown. Missing days are not filled.',
                  ),
                  const Text(
                    'Audio and keyboard counts below show available records, not proof that a forecast used them. Wearable coverage is unknown in this local view; see backend panels below.',
                  ),
                  SizedBox(
                    height: 190,
                    child: SingleChildScrollView(
                      scrollDirection: Axis.vertical,
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: DataTable(
                          columns: const [
                            DataColumn(label: Text('Day')),
                            DataColumn(label: Text('Journal entries')),
                            DataColumn(label: Text('Audio')),
                            DataColumn(label: Text('Typing sessions')),
                            DataColumn(label: Text('Forecast inputs')),
                            DataColumn(label: Text('Forecast model')),
                          ],
                          rows: rows.reversed
                              .map(
                                (r) => DataRow(
                                  cells: [
                                    DataCell(Text(r['date'])),
                                    DataCell(
                                      Text('${(r['scores'] as List).length}'),
                                    ),
                                    DataCell(Text('${r['audio']}')),
                                    DataCell(Text('${r['keyboard']}')),
                                    DataCell(
                                      Text(r['inputs'] ?? 'No saved forecast'),
                                    ),
                                    DataCell(Text(r['model'] ?? '—')),
                                  ],
                                ),
                              )
                              .toList(),
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    ),
  );
}
