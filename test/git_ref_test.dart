@Tags(['unit'])
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:podship/src/ops/deploy.dart';
import 'package:test/test.dart';

// `build.ref: origin/main` deploys what GitHub has, never the commit of the
// last fetch, nor a stale local `main` (presente, 2026-11-30).
void main() {
  late Directory tmp;
  late String bare, mine, theirs;

  Future<String> git(String dir, List<String> args) async {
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
    ], workingDirectory: dir);
    if (r.exitCode != 0) throw StateError('git $args: ${r.stderr}');
    return '${r.stdout}'.trim();
  }

  Future<String> commit(String dir, String text) async {
    File(p.join(dir, 'f.txt')).writeAsStringSync(text);
    await git(dir, ['add', 'f.txt']);
    await git(dir, ['commit', '-q', '-m', text]);
    return git(dir, ['rev-parse', 'HEAD']);
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('podship-ref-');
    bare = p.join(tmp.path, 'remote.git');
    mine = p.join(tmp.path, 'mine');
    theirs = p.join(tmp.path, 'theirs');
    await git(tmp.path, ['init', '-q', '--bare', bare]);
    await git(tmp.path, ['clone', '-q', bare, mine]);
    await commit(mine, 'one');
    await git(mine, ['push', '-q', 'origin', 'HEAD:main']);
    await git(tmp.path, ['clone', '-q', bare, theirs]);
  });
  tearDown(() => tmp.delete(recursive: true));

  test('origin/main is fetched before it is read', () async {
    final old = await git(mine, ['rev-parse', 'HEAD']);
    final pushed = await commit(theirs, 'two');
    await git(theirs, ['push', '-q', 'origin', 'HEAD:main']);

    expect((await GitInfo.read(mine, 'main')).sha, old);
    expect((await GitInfo.read(mine, 'origin/main')).sha, pushed);
    expect((await GitInfo.read(mine, 'refs/remotes/origin/main')).sha, pushed);
  });

  test('only remote-tracking refs are fetched', () async {
    expect(await remoteBranchOf(mine, 'origin/main'), (
      remote: 'origin',
      branch: 'main',
    ));
    expect(await remoteBranchOf(mine, 'main'), isNull);
    expect(await remoteBranchOf(mine, 'v1.0'), isNull);
    expect(await remoteBranchOf(mine, 'feature/x'), isNull);
    expect(await remoteBranchOf(mine, 'origin/'), isNull);
  });

  test('a failed fetch stops the deploy (no stale origin/main)', () async {
    await git(mine, ['remote', 'set-url', 'origin', p.join(tmp.path, 'nope')]);
    expect(
      () => GitInfo.read(mine, 'origin/main'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('stale'),
        ),
      ),
    );
  });
}
