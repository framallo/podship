@Tags(['unit'])
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:podship/podship.dart';
import 'package:podship/src/ops/context.dart';
import 'package:podship/src/ops/deploy.dart';
import 'package:podship/src/ops/state.dart';
import 'package:podship/src/ops/tests.dart';
import 'package:test/test.dart';

// `podship test` runs the suites of a deploy on a commit and records them
// as a deploy does: a later deploy of the same commit skips every suite,
// and an environment in `tests.gate` takes the commit (presente,
// 2026-11-30: main-check before the deploy).
void main() {
  late Directory tmp;
  late String repo, home;

  Future<String> git(List<String> args) async {
    final r = await Process.run('git', [
      '-c',
      'user.email=t@example.com',
      '-c',
      'user.name=t',
      '-c',
      'init.defaultBranch=main',
      '-c',
      'commit.gpgsign=false',
      ...args,
    ], workingDirectory: repo);
    if (r.exitCode != 0) throw StateError('git $args: ${r.stderr}');
    return '${r.stdout}'.trim();
  }

  String yaml() =>
      '''
project: demo
server_package: demo_server
compose:
  files: [docker-compose.yml]
tests:
  runner: local
  gate: [production]
  suites:
    - name: unit
      dir: demo_server
      command: 'test -f marker.txt && echo "00:01 +2: All tests passed!"'
environments:
  production:
    host: local
    dir: ${p.join(tmp.path, 'srv')}
    podship_home: $home
    ports: {web: 8087}
    health:
      url: http://127.0.0.1:{port:web}/health
    database: {name: demo}
''';

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('podship-testcmd-');
    repo = p.join(tmp.path, 'repo');
    home = p.join(tmp.path, 'home');
    Directory(p.join(repo, 'demo_server')).createSync(recursive: true);
    File(p.join(repo, 'demo_server', 'marker.txt')).writeAsStringSync('x');
    File(
      p.join(repo, 'demo_server', 'pubspec.yaml'),
    ).writeAsStringSync('name: demo_server\n');
    File(
      p.join(repo, 'docker-compose.yml'),
    ).writeAsStringSync('services: {}\n');
    await git(['init', '-q']);
    await git(['add', '.']);
    await git(['commit', '-q', '-m', 'one']);
  });
  tearDown(() => tmp.delete(recursive: true));

  Future<OperationResult> finish(Operation op) async {
    await op.events.drain<void>();
    return op.result;
  }

  test('records the suites; a deploy of the commit skips them', () async {
    final config = PodshipConfig.parse(yaml(), root: repo);
    final api = Podship(config, actor: 'test@example.com');
    final sha = await git(['rev-parse', 'HEAD']);

    final r = await finish(api.test('production', ref: 'HEAD'));
    expect(r.ok, isTrue, reason: r.error);
    expect(r.data['sha'], sha);

    final ctx = Ctx(config: config, ssh: Ssh(), log: Log.silent());
    expect(await findPassingTests(ctx, sha), 'production');
    final inputs = await computeDeployInputs(
      ctx: ctx,
      env: config.env('production'),
      git: GitInfo(sha),
      state: EnvState.empty(),
      source: SourceMode.git,
    );
    expect(inputs.suites!.prior.keys, ['unit']);
    expect(inputs.suites!.prior['unit']!.sha, sha);
    expect(inputs.suites!.prior['unit']!.passed, 2);
  });

  test('a failing suite fails the operation and records no pass', () async {
    await git(['rm', '-q', 'demo_server/marker.txt']);
    await git(['commit', '-q', '-m', 'two']);
    final config = PodshipConfig.parse(yaml(), root: repo);
    final api = Podship(config, actor: 'test@example.com');
    final sha = await git(['rev-parse', 'HEAD']);

    final r = await finish(api.test('production', ref: 'HEAD'));
    expect(r.ok, isFalse);
    expect(r.error, contains('tests failed'));
    final ctx = Ctx(config: config, ssh: Ssh(), log: Log.silent());
    expect(await findPassingTests(ctx, sha), isNull);
  });

  test('--dry-run runs nothing', () async {
    final config = PodshipConfig.parse(yaml(), root: repo);
    final api = Podship(config, actor: 'test@example.com', dryRun: true);
    final sha = await git(['rev-parse', 'HEAD']);
    final r = await finish(api.test('production', ref: 'HEAD'));
    expect(r.ok, isTrue, reason: r.error);
    final ctx = Ctx(config: config, ssh: Ssh(), log: Log.silent());
    expect(await findPassingTests(ctx, sha), isNull);
  });
}
