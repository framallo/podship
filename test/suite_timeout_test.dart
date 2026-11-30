@Tags(['unit'])
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:podship/podship.dart';
import 'package:podship/src/ops/context.dart';
import 'package:podship/src/ops/tests.dart';
import 'package:test/test.dart';

import 'fixtures.dart';

// A suite must never hang a deploy (presente, 2026-11-30: the gate printed
// its result, a process it started kept the output open, and the deploy
// waited 2 h past the 1 h timeout).
void main() {
  late Directory dir;
  late Ctx ctx;
  final saved = (suiteOutputGrace, suiteKillGrace);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('podship-timeout-');
    ctx = Ctx(
      config: PodshipConfig.parse(sampleConfig, root: '/work/demo'),
      ssh: Ssh(),
      log: Log.silent(),
    );
    suiteOutputGrace = const Duration(seconds: 1);
    suiteKillGrace = const Duration(seconds: 1);
  });
  tearDown(() async {
    suiteOutputGrace = saved.$1;
    suiteKillGrace = saved.$2;
    await dir.delete(recursive: true);
  });

  Future<bool> alive(String marker) async {
    final r = await Process.run('ps', ['-ax', '-o', 'command']);
    return '${r.stdout}'.contains(marker);
  }

  test('the timeout stops the suite and every process it started', () async {
    final marker = 'sleep 301.${pid % 1000}';
    final watch = Stopwatch()..start();
    final r = (await runSuitesLocally(
      ctx,
      [
        TestSuite(
          name: 'hang',
          dir: '.',
          command: '($marker; echo late) & echo started; $marker',
          timeoutSeconds: 1,
        ),
      ],
      dir.path,
      p.join(dir.path, 'logs'),
    )).single;
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    expect(r.ok, isFalse);
    expect(r.timedOut, isTrue);
    expect(File(r.log!).readAsStringSync(), contains('started'));
    expect(await alive(marker), isFalse);
  });

  test('a process left holding the output does not hold the result', () async {
    final marker = 'sleep 302.${pid % 1000}';
    final watch = Stopwatch()..start();
    final r = (await runSuitesLocally(
      ctx,
      [
        TestSuite(
          name: 'leaves',
          dir: '.',
          command: '($marker; echo late) & echo "00:01 +4: All tests passed!"',
          timeoutSeconds: 60,
        ),
      ],
      dir.path,
      p.join(dir.path, 'logs'),
    )).single;
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    expect(r.ok, isTrue);
    expect(r.timedOut, isFalse);
    expect(r.passed, 4);
    expect(await alive(marker), isFalse);
  });

  test('a suite that ends cleanly keeps its exit code', () async {
    final r = (await runSuitesLocally(
      ctx,
      [TestSuite(name: 'fails', dir: '.', command: 'echo out; exit 3')],
      dir.path,
      p.join(dir.path, 'logs'),
    )).single;
    expect(r.ok, isFalse);
    expect(r.exitCode, 3);
    expect(r.timedOut, isFalse);
  });
}
