import 'package:flutter_test/flutter_test.dart';
import 'package:digital_signage/utils/web_stall_policy.dart';

void main() {
  final start = DateTime(2026, 11, 23, 10);
  DateTime at(int seconds) => start.add(Duration(seconds: seconds));

  test('a page whose frames keep counting is never touched, even if it looks still', () {
    final policy = WebStallPolicy();
    for (var i = 0; i < 200; i++) {
      expect(policy.sample(now: at(i * 10), frames: '${i * 60}'), WebStallAction.none);
    }
  });

  test('a hidden page may stop drawing', () {
    final policy = WebStallPolicy();
    for (var i = 0; i < 20; i++) {
      expect(policy.sample(now: at(i * 10), frames: '5', visible: false), WebStallAction.none);
    }
  });

  test('frames that stop counting get a reload after the deadline, then a restart', () {
    final policy = WebStallPolicy();
    expect(policy.sample(now: at(0), frames: '100'), WebStallAction.none);
    expect(policy.sample(now: at(30), frames: '100'), WebStallAction.none);
    expect(policy.sample(now: at(45), frames: '100'), WebStallAction.reload);
    expect(policy.recovering, isTrue);
    // Still frozen after the reload: restart the player.
    expect(policy.sample(now: at(60), frames: '100'), WebStallAction.none);
    expect(policy.sample(now: at(90), frames: '100'), WebStallAction.restartPlayer);
  });

  test('a page that stops answering counts as frozen', () {
    final policy = WebStallPolicy();
    expect(policy.sample(now: at(0), frames: '1'), WebStallAction.none);
    expect(policy.sample(now: at(20), frames: null), WebStallAction.none);
    expect(policy.sample(now: at(45), frames: null), WebStallAction.reload);
  });

  test('a reload that works clears recovery, and a much later freeze reloads again', () {
    final policy = WebStallPolicy();
    policy.sample(now: at(0), frames: '1');
    expect(policy.sample(now: at(45), frames: '1'), WebStallAction.reload);
    expect(policy.sample(now: at(55), frames: '2'), WebStallAction.none);
    expect(policy.recovering, isFalse);
    // Frozen again 20 minutes later: outside the reload window, so reload.
    policy.sample(now: at(1200), frames: '9');
    expect(policy.sample(now: at(1245), frames: '9'), WebStallAction.reload);
  });

  test('a restart that did not help leads to one reboot, then only reloads', () {
    final policy = WebStallPolicy();
    final restarted = at(-300);
    policy.sample(now: at(0), frames: '1');
    expect(policy.sample(now: at(45), frames: '1', lastRestart: restarted), WebStallAction.reload);
    expect(policy.sample(now: at(90), frames: '1', lastRestart: restarted), WebStallAction.reboot);

    final again = WebStallPolicy();
    final rebooted = at(-600);
    again.sample(now: at(0), frames: '1');
    expect(again.sample(now: at(45), frames: '1', lastRestart: restarted, lastReboot: rebooted),
        WebStallAction.reload);
    expect(again.sample(now: at(90), frames: '1', lastRestart: restarted, lastReboot: rebooted),
        WebStallAction.reload);
  });

  test('a new page gets a fresh deadline', () {
    final policy = WebStallPolicy();
    policy.sample(now: at(0), frames: '1');
    policy.reset(at(40));
    expect(policy.sample(now: at(50), frames: '1'), WebStallAction.none);
    expect(policy.sample(now: at(80), frames: '1'), WebStallAction.none);
    expect(policy.sample(now: at(95), frames: '1'), WebStallAction.reload);
  });
}
