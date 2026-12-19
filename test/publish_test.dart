import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

import '../tool/publish.dart' as release;

void main() {
  late Directory root;
  File file(String path) => File('${root.path}/$path');
  void git(List<String> args) {
    final result = Process.runSync('git', args, workingDirectory: root.path);
    expect(result.exitCode, 0, reason: result.stderr.toString());
  }

  void member(String name, String version, [String? dependency]) {
    final dir = 'packages/$name';
    file('$dir/pubspec.yaml')
      ..createSync(recursive: true)
      ..writeAsStringSync('''
name: $name
version: $version
publish_to: none
resolution: workspace
dependencies:
  flutter:
    sdk: flutter
${dependency == null ? '' : '  $dependency:\n    path: ../$dependency'}
''');
    file('$dir/CHANGELOG.md').writeAsStringSync('## $version\n');
    file('$dir/README.md').writeAsStringSync('[说明](../../README.md)');
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('release_test_');
    file('pubspec.yaml').writeAsStringSync('''
name: fixture
environment:
  sdk: ^3.13.0
workspace: [packages/stream_audio, packages/backend, example]
''');
    file('LICENSE').writeAsStringSync('MIT License\nCopyright (c) fixture\n');
    member('stream_audio', '1.0.0', 'backend');
    member('backend', '0.2.1');
    file('packages/backend/LICENSE').writeAsStringSync('third-party');
    git(['init', '-q']);
    git(['add', '.']);
    git([
      '-c',
      'user.name=Fixture',
      '-c',
      'user.email=test@example.org',
      '-c',
      'commit.gpgsign=false',
      'commit',
      '-qm',
      'fixture',
    ]);
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('默认只预演并在副本中按实际版本转换依赖，保留第三方许可', () async {
    file('packages/backend/local.txt').writeAsStringSync('private');
    final source = file('packages/stream_audio/pubspec.yaml');
    final before = source.readAsStringSync();
    final calls = <String>[];
    late Directory staging;
    await release.runRelease(
      root,
      [],
      pub: (pkg, args) async {
        calls.add(pkg.name);
        expect(args, ['--dry-run']);
        staging = pkg.directory.parent.parent;
        final spec =
            loadYaml(pkg.file('pubspec.yaml').readAsStringSync()) as Map;
        expect(spec.containsKey('publish_to'), isFalse);
        expect(spec['dependencies']['flutter']['sdk'], 'flutter');
        if (pkg.name == 'stream_audio') {
          expect(spec['dependencies']['backend'], '^0.2.1');
        } else {
          expect(pkg.file('local.txt').existsSync(), isFalse);
          expect(
            pkg.file('LICENSE').readAsStringSync(),
            startsWith('MIT License'),
          );
          expect(
            pkg.file('LICENSE').readAsStringSync(),
            endsWith('third-party'),
          );
        }
        return 0;
      },
    );
    expect(calls, ['backend', 'stream_audio']);
    expect(staging.existsSync(), isFalse);
    expect(source.readAsStringSync(), before);
  });

  test('拒绝冲突参数、脏工作区正式发布和循环依赖', () async {
    Future<int> forbidden(
      release.ReleasePackage pkg,
      List<String> args,
    ) async => fail('不应调用 Pub');
    await expectLater(
      release.runRelease(root, ['--publish', '--dry-run'], pub: forbidden),
      throwsArgumentError,
    );
    member('backend', '0.2.1', 'stream_audio');
    await expectLater(
      release.runRelease(root, ['--publish'], pub: forbidden),
      throwsA(predicate((e) => e.toString().contains('工作区干净'))),
    );
    await expectLater(
      release.runRelease(root, ['--dry-run'], pub: forbidden),
      throwsA(predicate((e) => e.toString().contains('循环依赖'))),
    );
  });

  test('模拟续发时先预演全部包，再只处理指定包', () async {
    final calls = <String>[];
    await release.runRelease(
      root,
      ['--publish', 'stream_audio'],
      pub: (pkg, args) async {
        calls.add([pkg.name, ...args].join(' '));
        return 0;
      },
    );
    expect(calls, [
      'backend --dry-run',
      'stream_audio --dry-run',
      'stream_audio',
    ]);
  });

  for (final failAt in [2, 3]) {
    test('模拟 Pub 第 $failAt 步失败后停止，只有全部预演成功才可上传', () async {
      final calls = <String>[];
      late Directory staging;
      await expectLater(
        release.runRelease(
          root,
          ['--publish'],
          pub: (pkg, args) async {
            calls.add('${pkg.name} ${args.join(" ")}'.trim());
            staging = pkg.directory.parent.parent;
            return calls.length == failAt ? 1 : 0;
          },
        ),
        throwsStateError,
      );
      expect(calls, [
        'backend --dry-run',
        'stream_audio --dry-run',
        if (failAt == 3) 'backend',
      ]);
      expect(staging.existsSync(), isFalse);
    });
  }
}
