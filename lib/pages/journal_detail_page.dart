import 'dart:async';

import 'package:flutter/material.dart';
import 'package:hive/hive.dart';
import '../models/journal_entry.dart';
import '../models/sync_status.dart';
import '../services/data_service.dart';
import '../services/keyboard_tracking_service.dart';
import '../widgets/evaluation_feedback_card.dart';

class JournalDetailPage extends StatefulWidget {
  final String entryId;
  final Box<JournalEntry> journalBox;
  final DataService dataService;

  const JournalDetailPage({
    super.key,
    required this.entryId,
    required this.journalBox,
    required this.dataService,
  });

  @override
  State<JournalDetailPage> createState() => _JournalDetailPageState();
}

class _JournalDetailPageState extends State<JournalDetailPage> {
  late Box<JournalEntry> journalBox;
  late JournalEntry entry;
  late TextEditingController controller;
  KeyboardTextControllerTracker? _keyboardTracker;

  @override
  void initState() {
    super.initState();
    journalBox = widget.journalBox;
    entry = journalBox.get(widget.entryId)!;
    controller = TextEditingController(text: entry.text);
    _keyboardTracker = KeyboardTrackingService(dataService: widget.dataService)
        .attachTextController(
          controller: controller,
          fieldContext: 'journal_entry_edit',
        );
  }

  Future<void> _save() async {
    await _keyboardTracker?.flush();
    entry.text = controller.text.trim();
    entry.date = DateTime.now(); // update modified date
    await entry.save();
    await widget.dataService.syncJournalEntryToCloud(entry);
    if (!mounted) return;
    if (entry.syncStatus == SyncStatus.conflict) {
      await _reviewConflict();
      return;
    }
    Navigator.pop(context);
  }

  Future<void> _reviewConflict() async {
    try {
      final remote = await widget.dataService.journalConflictCloudCopy(
        entry.id,
      );
      if (!mounted) return;
      final keepLocal = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Review sync conflict'),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Your local edit is saved on this device.'),
                const SizedBox(height: 12),
                Text(entry.text),
                const Divider(),
                Text(
                  remote == null
                      ? 'This entry was deleted in the cloud.'
                      : 'Cloud version:',
                ),
                if (remote != null) Text(remote.text),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Decide later'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(
                remote == null ? 'Respect deletion' : 'Use cloud version',
              ),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(
                remote == null ? 'Restore as new entry' : 'Keep my edit',
              ),
            ),
          ],
        ),
      );
      if (keepLocal == null) return;
      final result = await widget.dataService.resolveJournalConflict(
        entry,
        remote,
        keepLocal: keepLocal,
      );
      if (!mounted) return;
      if (result?.syncStatus == SyncStatus.conflict) {
        setState(() {
          entry = result!;
          controller.text = entry.text;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'The cloud changed again. Both versions remain saved; review again.',
            ),
          ),
        );
      } else {
        Navigator.pop(context);
      }
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Conflict review is unavailable. Your local edit is still saved.',
            ),
          ),
        );
    }
  }

  @override
  void dispose() {
    unawaited(_keyboardTracker?.dispose());
    controller.dispose();
    super.dispose();
  }

  Future<void> _delete() async {
    try {
      await widget.dataService.deleteJournalEntry(entry);
      await journalBox.delete(entry.id);
      if (!mounted) return;
      Navigator.pop(context);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Deletion did not complete. Your entry is still saved; retry when connected.',
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text("Edit Entry"),
        actions: [
          IconButton(icon: const Icon(Icons.delete), onPressed: _delete),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          children: [
            if (entry.syncStatus == SyncStatus.conflict)
              ListTile(
                title: const Text('This entry needs sync review'),
                subtitle: const Text('Your local edit has been preserved.'),
                trailing: TextButton(
                  onPressed: _reviewConflict,
                  child: const Text('Review'),
                ),
              ),
            Expanded(
              child: TextField(
                controller: controller,
                autofocus: true,
                keyboardType: TextInputType.multiline,
                maxLines: null,
                expands: true,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  hintText: "Edit your entry...",
                ),
              ),
            ),
            if (entry.sentimentLabel != null) ...[
              const SizedBox(height: 12),
              EvaluationFeedbackCard(
                dataService: widget.dataService,
                targetType: 'sentiment_analysis',
                targetDate: entry.id,
                journalEntryId: entry.id,
                title: 'Rate sentiment analysis',
                confidence: entry.sentimentScore?.abs(),
                modelVersion: entry.sentimentSource,
                insight:
                    '${entry.sentimentLabel} (${entry.sentimentScore?.toStringAsFixed(3) ?? 'unknown'})',
                showHelpfulness: false,
                accuracyLabel: 'Sentiment accuracy',
              ),
            ],
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: _save,
                child: const Text("Save Changes"),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
