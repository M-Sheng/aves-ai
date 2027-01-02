import 'dart:convert';
import 'dart:io';

import 'package:aves/services/ai_tagging_background_service.dart';
import 'package:aves/services/on_device_wd14_tagger.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory dir;
  late File file;
  late String native;
  late int queries;
  void write(String state, {String id = 'job', int updated = 1}) {
    file.writeAsStringSync(
      jsonEncode({
        'jobId': id,
        'state': state,
        'updatedAt': updated,
        'done': 7,
      }),
    );
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('aves-job-');
    file = File('${dir.path}/ai_tagging_status.json');
    native = 'MISSING';
    queries = 0;
    messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, (call) async {
      if (call.method == 'dir') return dir.path;
      expect(call.method, 'backgroundTaggingState');
      expect(call.arguments['jobId'], 'job');
      queries++;
      if (native == 'race') {
        write('completed');
        return 'SUCCEEDED';
      }
      return native;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, null);
    if (file.existsSync()) file.deleteSync();
    dir.deleteSync();
  });

  for (final pair in {
    'MISSING': 'failed',
    'FAILED': 'failed',
    'CANCELLED': 'cancelled',
    'SUCCEEDED': 'completed',
    'RUNNING': 'running',
    'ENQUEUED': 'running',
    'BLOCKED': 'running',
  }.entries) {
    test('stale running snapshot and ${pair.key}', () async {
      write('running');
      native = pair.key;
      final result = await AiTaggingBackground.readJobStatus('job');
      expect(result?['state'], pair.value);
      expect(result?['done'], 7);
      expect(queries, 1);
    });
  }

  test('fresh progress and terminal results require no platform query', () async {
    write('starting', updated: DateTime.now().millisecondsSinceEpoch);
    expect((await AiTaggingBackground.readJobStatus('job'))?['state'], 'starting');
    write('completed');
    expect((await AiTaggingBackground.readJobStatus('job'))?['state'], 'completed');
    expect(queries, 0);
  });

  test('a previous job cannot finish a newly queued job', () async {
    write('completed', id: 'previous');
    native = 'ENQUEUED';
    expect(await AiTaggingBackground.readJobStatus('job'), isNull);
    final status = await AiTaggingBackground.readJobStatus('job', checkMissing: true);
    expect(status?['state'], 'starting');
    expect(status?['done'], isNull);
  });

  test('prefer final snapshot written while querying WorkManager', () async {
    write('running');
    native = 'race';
    final result = await AiTaggingBackground.readJobStatus('job');
    expect(result, jsonDecode(file.readAsStringSync()));
  });

  test('unreadable JSON falls back to the matching worker', () async {
    file.writeAsStringSync('{');
    native = 'FAILED';
    final status = await AiTaggingBackground.readJobStatus('job', checkMissing: true);
    expect(status?['state'], 'failed');
  });

  test('stopping a disappeared job releases the page', () async {
    write('starting');
    final result = await AiTaggingBackground.readJobStatus('job', stopping: true);
    expect(result?['state'], 'cancelled');
  });
}
