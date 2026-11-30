// The test stages of a deploy.
//
// Blocking suites run after the files are exported and before anything is
// built or uploaded (local runner), or in a throwaway container on the
// server from the uploaded files, before the images are built (container
// runner). A failed blocking suite stops the deploy. Suites with
// `blocks: false` run the same way after the switch; a failure is reported
// and never rolls back. Results go into the operation result, the history,
// and per-commit records on the server (`<sha>.json` for the gate,
// `<sha>.after.json` for the rest) that other environments read to decide
// whether a commit has passed its tests.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../api/events.dart';
import '../config/config.dart';
import '../remote/ssh.dart';
import 'context.dart';

/// A run that passed before with the same inputs as a suite has now.
class PriorPass {
  PriorPass({
    required this.sha,
    required this.env,
    required this.at,
    this.passed = 0,
  });

  factory PriorPass.fromJson(Map<String, Object?> j) => PriorPass(
    sha: '${j['sha']}',
    env: '${j['env']}',
    at: '${j['at']}',
    passed: (j['passed'] as num? ?? 0).toInt(),
  );

  final String sha;
  final String env;
  final String at;
  final int passed;
}

/// What the test stage knows before it runs: each suite's input hash, and
/// the suites whose inputs passed before (they are skipped).
class SuitePlan {
  SuitePlan({this.hashes = const {}, this.prior = const {}});

  /// Suite name → input hash (suites without a hash always run).
  final Map<String, String> hashes;

  /// Suite name → the earlier passing run with the same hash.
  final Map<String, PriorPass> prior;

  bool skips(TestSuite s) => prior.containsKey(s.name);
}

/// The result of a suite that did not run because nothing changed.
SuiteResult _unchanged(TestSuite s, SuitePlan plan) {
  final prior = plan.prior[s.name]!;
  return SuiteResult(
    suite: s.name,
    ok: true,
    duration: Duration.zero,
    passed: prior.passed,
    inputsHash: plan.hashes[s.name],
    sameAs: prior.sha,
  );
}

final _summary = RegExp(r'\+(\d+)(?: ~(\d+))?(?: -(\d+))?: ');
final _failedTest = RegExp(r'^\d\d:\d\d \+\d+(?: ~\d+)? -\d+: (.*?) \[E\]\s*$');

/// Parses the counts and failed tests from `dart test` / `flutter test`
/// output (the compact or expanded reporter).
({int passed, int skipped, int failed, List<String> failures}) parseTestOutput(
  String output,
) {
  var passed = 0, skipped = 0, failed = 0;
  final failures = <String>{};
  for (final raw in const LineSplitter().convert(output)) {
    final line = raw.replaceAll(RegExp(r'\x1B\[[0-9;]*[A-Za-z]'), '');
    for (final m in _summary.allMatches(line)) {
      passed = int.parse(m[1]!);
      skipped = int.tryParse(m[2] ?? '') ?? 0;
      failed = int.tryParse(m[3] ?? '') ?? 0;
    }
    final f = _failedTest.firstMatch(line.trim());
    if (f != null) failures.add(f[1]!);
  }
  return (
    passed: passed,
    skipped: skipped,
    failed: failed,
    failures: failures.toList(),
  );
}

/// Runs [suites] on this machine in [root]. Emits suite events and writes
/// each suite's output to [logDir]. Never throws for a failing suite.
/// With [parallel], the suites run at the same time. Suites that [plan]
/// marks as unchanged do not run.
Future<List<SuiteResult>> runSuitesLocally(
  Ctx ctx,
  List<TestSuite> suites,
  String root,
  String logDir, {
  bool parallel = true,
  SuitePlan? plan,
}) async {
  Directory(logDir).createSync(recursive: true);
  final p0 = plan ?? SuitePlan();
  Future<SuiteResult> one(TestSuite s) async {
    if (p0.skips(s)) {
      final r = _unchanged(s, p0);
      ctx.log.emit(SuiteFinished(r));
      return r;
    }
    return _runLocally(ctx, s, root, logDir, p0.hashes[s.name]);
  }

  if (parallel) return Future.wait(suites.map(one));
  final out = <SuiteResult>[];
  for (final s in suites) {
    out.add(await one(s));
  }
  return out;
}

Future<SuiteResult> _runLocally(
  Ctx ctx,
  TestSuite s,
  String root,
  String logDir,
  String? hash,
) async {
  ctx.log.emit(SuiteStarted(s.name, s.command));
  final watch = Stopwatch()..start();
  final logFile = File(p.join(logDir, '${s.name}.log'));
  final sink = logFile.openWrite();
  final buffer = StringBuffer();
  final group = await startSuiteProcess(s.command, p.join(root, s.dir));
  _track(group);
  final proc = group.process;
  await proc.stdin.close();
  var timedOut = false;
  Timer? hard;
  final timer = Timer(Duration(seconds: s.timeoutSeconds), () {
    timedOut = true;
    ctx.log.warn(
      'tests ${s.name}: no end after ${s.timeoutSeconds} s; '
      'stopping it and its processes',
    );
    group.signal(ProcessSignal.sigterm);
    hard = Timer(suiteKillGrace, () => group.signal(ProcessSignal.sigkill));
  });
  final seen = <String>{};
  void onLine(String l) {
    sink.writeln(l);
    buffer.writeln(l);
    final clean = l.replaceAll(RegExp(r'\x1B\[[0-9;]*[A-Za-z]'), '').trim();
    final f = _failedTest.firstMatch(clean);
    if (f != null && seen.add(f[1]!)) ctx.log.emit(TestFailed(s.name, f[1]!));
    if (ctx.log.verbose) ctx.log.output(l);
  }

  final pipes = [
    for (final stream in [proc.stdout, proc.stderr])
      stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(onLine),
  ];
  final pipesDone = Future.wait([for (final x in pipes) x.asFuture<void>()]);
  final code = await proc.exitCode;
  timer.cancel();
  // The suite's shell ended, but a process it started (a server, a
  // browser, a database) may still hold its output open: a deploy of
  // 2026-11-30 waited 2 h past the suite's timeout for one. Give the
  // output a short grace, then stop the suite's processes and stop reading.
  await pipesDone.timeout(
    suiteOutputGrace,
    onTimeout: () async {
      ctx.log.warn(
        'tests ${s.name}: processes of the suite still held its output '
        '${suiteOutputGrace.inSeconds} s after it ended; stopped them',
      );
      group.signal(ProcessSignal.sigterm);
      await Future<void>.delayed(const Duration(seconds: 2));
      group.signal(ProcessSignal.sigkill);
      for (final x in pipes) {
        await x.cancel();
      }
      return const [];
    },
  );
  hard?.cancel();
  _untrack(group);
  await sink.close();
  final parsed = parseTestOutput(buffer.toString());
  final r = SuiteResult(
    suite: s.name,
    ok: code == 0 && !timedOut,
    duration: watch.elapsed,
    passed: parsed.passed,
    skipped: parsed.skipped,
    failed: parsed.failed,
    failures: parsed.failures,
    exitCode: code,
    timedOut: timedOut,
    log: logFile.path,
    inputsHash: hash,
  );
  ctx.log.emit(SuiteFinished(r));
  return r;
}

/// How long a suite's output may stay open after its shell ends.
Duration suiteOutputGrace = const Duration(seconds: 30);

/// How long a suite has after SIGTERM (its timeout) before SIGKILL.
Duration suiteKillGrace = const Duration(seconds: 20);

/// A suite's process, in its own process group when the machine allows it,
/// so a timeout stops the suite and everything it started.
class SuiteProcess {
  SuiteProcess(this.process, {required this.grouped});
  final Process process;

  /// True when [process] leads its own process group.
  final bool grouped;

  /// Sends [sig] to the suite's process group (or to the shell alone).
  void signal(ProcessSignal sig) {
    if (grouped) {
      final name = sig == ProcessSignal.sigkill ? 'KILL' : 'TERM';
      try {
        Process.runSync('kill', ['-$name', '--', '-${process.pid}']);
        return;
      } catch (_) {}
    }
    process.kill(sig);
  }
}

// The suites that run now. A suite has its own process group, so Ctrl-C
// in the terminal (SIGINT to podship's group) no longer reaches it: while
// one runs, podship stops every live suite's group on SIGINT or SIGTERM,
// then exits as the signal would have (130, 143).
final _live = <SuiteProcess>{};
final _signals = <StreamSubscription<ProcessSignal>>[];

void _track(SuiteProcess s) {
  _live.add(s);
  if (_signals.isNotEmpty || !s.grouped) return;
  void stopAll(ProcessSignal sig) {
    for (final x in _live.toList()) {
      x.signal(ProcessSignal.sigterm);
    }
    exit(sig == ProcessSignal.sigint ? 130 : 143);
  }

  for (final sig in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
    _signals.add(sig.watch().listen(stopAll));
  }
}

void _untrack(SuiteProcess s) {
  _live.remove(s);
  if (_live.isNotEmpty) return;
  for (final x in _signals) {
    x.cancel();
  }
  _signals.clear();
}

/// Starts `bash -c [command]` in [cwd]: in a new process group (perl's
/// setpgrp, then exec, so the shell keeps the pid) when perl exists.
Future<SuiteProcess> startSuiteProcess(String command, String cwd) async {
  const perl = '/usr/bin/perl';
  if (!Platform.isWindows && File(perl).existsSync()) {
    final proc = await Process.start(perl, [
      '-e',
      r'setpgrp(0, 0); exec @ARGV or die "exec: $!"',
      'bash',
      '-c',
      command,
    ], workingDirectory: cwd);
    return SuiteProcess(proc, grouped: true);
  }
  final proc = await Process.start('bash', [
    '-c',
    command,
  ], workingDirectory: cwd);
  return SuiteProcess(proc, grouped: false);
}

/// The script that runs one suite in a container on the server, from the
/// release files in [filesDir]. It prints the output, then
/// `PODSHIP_TEST_EXIT=<code>`.
String containerSuiteScript(TestSuite s, String filesDir) {
  final image = s.image ?? 'dart:stable';
  return '''
set +e
timeout ${s.timeoutSeconds} docker run --rm -v ${shq(filesDir)}:/w -w ${shq(p.posix.join('/w', s.dir))} ${shq(image)} bash -c ${shq(s.command)} 2>&1
echo "PODSHIP_TEST_EXIT=\$?"
''';
}

/// Runs [suites] in containers on [env]'s server. Suites that [plan]
/// marks as unchanged do not run.
Future<List<SuiteResult>> runSuitesInContainers(
  Ctx ctx,
  EnvConfig env,
  List<TestSuite> suites,
  String filesDir,
  String logDir, {
  bool parallel = true,
  SuitePlan? plan,
}) async {
  Directory(logDir).createSync(recursive: true);
  final p0 = plan ?? SuitePlan();
  Future<SuiteResult> one(TestSuite s) async {
    if (p0.skips(s)) {
      final r = _unchanged(s, p0);
      ctx.log.emit(SuiteFinished(r));
      return r;
    }
    return _runInContainer(ctx, env, s, filesDir, logDir, p0.hashes[s.name]);
  }

  if (parallel) return Future.wait(suites.map(one));
  final out = <SuiteResult>[];
  for (final s in suites) {
    out.add(await one(s));
  }
  return out;
}

Future<SuiteResult> _runInContainer(
  Ctx ctx,
  EnvConfig env,
  TestSuite s,
  String filesDir,
  String logDir,
  String? hash,
) async {
  {
    ctx.log.emit(
      SuiteStarted(
        s.name,
        '${s.command} (in ${s.image ?? 'dart:stable'} on ${env.host})',
      ),
    );
    final watch = Stopwatch()..start();
    final buffer = StringBuffer();
    var code = -1;
    final seen = <String>{};
    await ctx.ssh.lines(
      env.host,
      ctx.header(env) + containerSuiteScript(s, filesDir),
      (l, _) {
        final m = RegExp(r'^PODSHIP_TEST_EXIT=(\d+)$').firstMatch(l);
        if (m != null) {
          code = int.parse(m[1]!);
          return;
        }
        buffer.writeln(l);
        final f = _failedTest.firstMatch(
          l.replaceAll(RegExp(r'\x1B\[[0-9;]*[A-Za-z]'), '').trim(),
        );
        if (f != null && seen.add(f[1]!)) {
          ctx.log.emit(TestFailed(s.name, f[1]!));
        }
      },
    );
    final logFile = File(p.join(logDir, '${s.name}.log'))
      ..writeAsStringSync(buffer.toString());
    final parsed = parseTestOutput(buffer.toString());
    final r = SuiteResult(
      suite: s.name,
      ok: code == 0,
      duration: watch.elapsed,
      passed: parsed.passed,
      skipped: parsed.skipped,
      failed: parsed.failed,
      failures: parsed.failures,
      exitCode: code,
      timedOut: code == 124,
      log: logFile.path,
      inputsHash: hash,
    );
    ctx.log.emit(SuiteFinished(r));
    return r;
  }
}

/// One line about a failed suite, for logs and errors:
/// `ui (2 failed, exit code 1: a; b; log /tmp/x/ui.log)`.
String failureSummary(SuiteResult r) =>
    '${r.suite} (${r.timedOut ? 'timed out' : '${r.failed} failed, exit code ${r.exitCode}${r.failures.isEmpty ? '' : ': ${r.failures.take(5).join('; ')}'}'}; log ${r.log})';

/// The after-deploy suites of [sha] that failed, from the `after` record on
/// any environment's server; empty when none failed or none ran.
Future<List<String>> findAfterFailures(Ctx ctx, String sha) async {
  final seen = <String>{};
  for (final e in ctx.config.environments.values) {
    if (!seen.add('${e.host} ${e.podshipHome}')) continue;
    try {
      final out = await ctx.query(
        e,
        'cat ${shq(testRecordPath(e, ctx.config.project, sha, kind: 'after'))} 2>/dev/null || true',
      );
      if (out.trim().isEmpty) continue;
      final j = jsonDecode(out) as Map<String, Object?>;
      if (j['ok'] == true) continue;
      return [
        for (final s in (j['suites'] as List? ?? const []))
          if (s is Map && s['ok'] != true) '${s['suite']}',
      ];
    } catch (_) {}
  }
  return const [];
}

/// Where a commit's test record lives on a server. [kind] names another
/// record of the same commit: `after` for the suites that ran after the
/// switch (REV-18), kept apart so the gate's record stays what it was.
String testRecordPath(
  EnvConfig env,
  String project,
  String sha, {
  String kind = '',
}) => p.posix.join(
  env.podshipHome,
  'history',
  project,
  'tests',
  kind.isEmpty ? '$sha.json' : '$sha.$kind.json',
);

/// Where the record of a passing run with input hash [hash] lives:
/// `<podship_home>/history/<project>/tests/by-hash/<suite>-<hash>.json`.
String suiteHashPath(
  EnvConfig env,
  String project,
  String suite,
  String hash,
) => p.posix.join(
  env.podshipHome,
  'history',
  project,
  'tests',
  'by-hash',
  '$suite-$hash.json',
);

/// Finds, on the servers of the project, a passing run for each suite whose
/// current input hash is in [hashes]. One ssh call per distinct server.
Future<Map<String, PriorPass>> findPriorPasses(
  Ctx ctx,
  Map<String, String> hashes,
) async {
  final out = <String, PriorPass>{};
  if (hashes.isEmpty) return out;
  final seen = <String>{};
  for (final e in ctx.config.environments.values) {
    if (!seen.add('${e.host} ${e.podshipHome}')) continue;
    final script = StringBuffer();
    for (final h in hashes.entries) {
      if (out.containsKey(h.key)) continue;
      final path = suiteHashPath(e, ctx.config.project, h.key, h.value);
      script.writeln(
        'if [ -f ${shq(path)} ]; then printf \'%s\\t\' ${shq(h.key)}; tr -d \'\\n\' < ${shq(path)}; echo; fi',
      );
    }
    if (script.isEmpty) break;
    try {
      final text = await ctx.query(e, script.toString());
      for (final line in const LineSplitter().convert(text)) {
        final tab = line.indexOf('\t');
        if (tab < 1) continue;
        final suite = line.substring(0, tab);
        final j = jsonDecode(line.substring(tab + 1));
        if (j is Map<String, Object?> && j['ok'] == true) {
          out[suite] = PriorPass.fromJson(j);
        }
      }
    } catch (_) {
      // A server that does not answer only means no skip.
    }
  }
  return out;
}

/// Writes the test record of [sha] (and the suite logs) on [env]'s server.
/// Returns the record path.
Future<String> writeTestRecord(
  Ctx ctx,
  EnvConfig env,
  String sha,
  List<SuiteResult> results, {
  String kind = '',
}) async {
  final path = testRecordPath(env, ctx.config.project, sha, kind: kind);
  final dir = p.posix.dirname(path);
  final remote = <SuiteResult>[];
  for (final r in results) {
    final remoteLog = '$dir/$sha-${r.suite}.log';
    if (r.log != null && File(r.log!).existsSync()) {
      await ctx.query(
        env,
        'mkdir -p ${shq(dir)} && cat > ${shq(remoteLog)}',
        stdin: File(r.log!).readAsBytesSync(),
      );
    }
    remote.add(
      SuiteResult.fromJson({
        ...r.toJson(),
        if (r.log != null) 'log': remoteLog,
      }),
    );
  }
  final record = {
    'sha': sha,
    'env': env.name,
    if (kind.isNotEmpty) 'kind': kind,
    'ok': results.every((r) => r.ok),
    'at': DateTime.now().toUtc().toIso8601String(),
    'suites': [for (final r in remote) r.toJson()],
  };
  await ctx.query(
    env,
    'mkdir -p ${shq(dir)} && cat > ${shq(path)}',
    stdin: utf8.encode('${jsonEncode(record)}\n'),
  );
  // A passing suite with a hash lets the next deploy with the same inputs
  // skip it. A skipped suite keeps the record of the run it stands on.
  for (final r in remote) {
    final h = r.inputsHash;
    if (h == null || !r.ok || r.unchanged) continue;
    await writeHashPass(
      ctx,
      env,
      suite: r.suite,
      hash: h,
      sha: sha,
      passed: r.passed,
      at: '${record['at']}',
    );
  }
  return path;
}

/// Records that [suite] (a suite name, or `gate`) passed at [sha] with input
/// hash [hash], so the next deploy with the same inputs skips it.
Future<void> writeHashPass(
  Ctx ctx,
  EnvConfig env, {
  required String suite,
  required String hash,
  required String sha,
  int passed = 0,
  String? at,
}) async {
  final hp = suiteHashPath(env, ctx.config.project, suite, hash);
  final j = jsonEncode({
    'suite': suite,
    'hash': hash,
    'sha': sha,
    'env': env.name,
    'at': at ?? DateTime.now().toUtc().toIso8601String(),
    'ok': true,
    'passed': passed,
  });
  await ctx.query(
    env,
    'mkdir -p ${shq(p.posix.dirname(hp))} && printf \'%s\\n\' ${shq(j)} > ${shq(hp)}',
  );
}

/// Finds a passing test record of [sha] on any environment's server.
/// Returns the environment name, or null.
Future<String?> findPassingTests(Ctx ctx, String sha) async {
  final seen = <String>{};
  for (final e in ctx.config.environments.values) {
    final key = '${e.host} ${e.podshipHome}';
    if (!seen.add(key)) continue;
    try {
      final out = await ctx.query(
        e,
        'cat ${shq(testRecordPath(e, ctx.config.project, sha))} 2>/dev/null || true',
      );
      if (out.trim().isEmpty) continue;
      final j = jsonDecode(out) as Map<String, Object?>;
      if (j['ok'] == true) return '${j['env']}';
    } catch (_) {}
  }
  return null;
}
