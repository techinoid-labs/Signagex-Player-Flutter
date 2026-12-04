import 'dart:convert';

import 'package:digital_signage/services/data_saving_log_batcher.dart';
import 'package:flutter_test/flutter_test.dart';

String log(String text) => jsonEncode({'action': 'player_logs', 'log': text, 'type': 'info'});

void main() {
  late List<String> sent;
  late bool saving;
  late bool online;
  late DateTime now;
  late DataSavingLogBatcher batcher;

  setUp(() {
    sent = [];
    saving = false;
    online = true;
    now = DateTime(2026, 12, 3, 10, 0);
    batcher = DataSavingLogBatcher(
      send: (topic, message) => sent.add(jsonDecode(message)['log'] as String),
      holding: () => saving,
      canSend: () => online,
      clock: () => now,
      maxHeld: 3,
    );
  });
  tearDown(() => batcher.dispose());

  test('only player_logs lines are batched, and only while data saving is on', () {
    expect(batcher.offer('abc', log('a')), isFalse, reason: 'data saving off: sent as usual');
    saving = true;
    expect(batcher.offer('abc', jsonEncode({'action': 'resource_usage'})), isFalse);
    expect(batcher.offer('abc', jsonEncode({'action': 'content_synced', 'note': 'player_logs'})), isFalse);
    expect(batcher.offer('abc', 'not json player_logs'), isFalse);
    expect(batcher.offer('abc', log('b')), isTrue);
    expect(batcher.heldCount, 1);
  });

  test('the first batch goes on the next tick, then at most every 15 minutes', () {
    saving = true;
    batcher.offer('abc', log('a'));
    batcher.tick();
    expect(sent, ['a']);
    batcher.offer('abc', log('b'));
    batcher.offer('abc', log('c'));
    now = now.add(const Duration(minutes: 14));
    batcher.tick();
    expect(sent, ['a'], reason: 'still inside the 15 minutes');
    now = now.add(const Duration(minutes: 1));
    batcher.tick();
    expect(sent, ['a', 'b', 'c']);
  });

  test('turning data saving off sends what waited first, in order', () {
    saving = true;
    batcher.offer('abc', log('a'));
    batcher.tick();
    batcher.offer('abc', log('b'));
    saving = false;
    expect(batcher.offer('abc', log('c')), isFalse);
    expect(sent, ['a', 'b'], reason: 'b goes before c is sent by the caller');
    expect(batcher.heldCount, 0);
  });

  test('a batch waits while the screen is offline; nothing is lost', () {
    saving = true;
    online = false;
    batcher.offer('abc', log('a'));
    batcher.tick();
    expect(sent, isEmpty);
    expect(batcher.heldCount, 1);
    online = true;
    batcher.tick();
    expect(sent, ['a']);
  });

  test('beyond the bound the oldest lines go first', () {
    saving = true;
    for (final t in ['a', 'b', 'c', 'd']) {
      batcher.offer('abc', log(t));
    }
    batcher.flush();
    expect(sent, ['b', 'c', 'd']);
  });
}
