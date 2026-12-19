import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:yaml/yaml.dart';
import 'package:yaml_edit/yaml_edit.dart';

const repository = 'https://github.com/vonhezhou/stream_audio';

class ReleasePackage {
  ReleasePackage(this.directory)
    : spec = loadYaml(
        File(p.join(directory.path, 'pubspec.yaml')).readAsStringSync(),
      ) as YamlMap;

  final Directory directory;
  final YamlMap spec;
  String get name => spec['name'] as String;
  late final version = Version.parse(spec['version'] as String);
  File file(String name) => File(p.join(directory.path, name));
}

String _git(Directory root, List<String> args) {
  final result = Process.runSync('git', args, workingDirectory: root.path);
  if (result.exitCode != 0) throw StateError(result.stderr.toString());
  return result.stdout as String;
}

// 仅收集工作区声明的产品包，排除 example、缓存、构建产物和未跟踪文件。
List<ReleasePackage> prepare(Directory root, Directory staging) {
  final workspace = loadYaml(
    File(p.join(root.path, 'pubspec.yaml')).readAsStringSync(),
  ) as YamlMap;
  final members = (workspace['workspace'] as List)
      .cast<String>()
      .where((path) => path.startsWith('packages/'))
      .toList();
  final files = _git(root, [
    'ls-files',
    '-z',
    '--',
    'LICENSE',
    'packages',
  ]).split('\u0000');
  if (!files.contains('LICENSE')) throw StateError('请先将项目 LICENSE 纳入 Git');
  final license = File(p.join(root.path, 'LICENSE')).readAsStringSync();
  if (!license.startsWith('MIT License') ||
      !license.contains('Copyright (c)')) {
    throw StateError('项目 LICENSE 缺少 MIT 许可或版权信息');
  }
  final packages = <String, ReleasePackage>{};
  for (final member in members) {
    if (p.posix.split(member).length != 2 ||
        p.posix.normalize(member) != member) {
      throw StateError('无效的工作区路径 $member');
    }
    for (final path in files.where((path) => path.startsWith('$member/'))) {
      final source = File(p.join(root.path, path));
      if (FileSystemEntity.isLinkSync(source.path)) {
        throw StateError('不支持符号链接 $path');
      }
      final copy = File(p.join(staging.path, path));
      copy.parent.createSync(recursive: true);
      source.copySync(copy.path);
    }
    final package = ReleasePackage(Directory(p.join(staging.path, member)));
    final name = package.name;
    if (member != 'packages/$name' || packages.containsKey(name)) {
      throw StateError('包名重复或与目录不符 $member');
    }
    if (package.spec['publish_to'] != 'none' ||
        package.spec['resolution'] != 'workspace' ||
        package.spec.containsKey('dependency_overrides') ||
        package.file('pubspec_overrides.yaml').existsSync()) {
      throw StateError('$name 发布源、工作区或依赖覆盖配置异常');
    }
    final changelog = package.file('CHANGELOG.md').readAsLinesSync();
    if (changelog.isEmpty ||
        changelog.first.trim() != '## ${package.version}') {
      throw StateError('$name 的 CHANGELOG.md 首行应为 ## ${package.version}');
    }
    final notice = package.file('LICENSE');
    final existing = notice.existsSync() ? notice.readAsStringSync() : '';
    if (existing != license) {
      if (existing.startsWith('MIT License')) {
        throw StateError('$name 的 MIT 许可与仓库根目录不一致');
      }
      notice.writeAsStringSync(
        existing.isEmpty ? license : '$license\n$existing',
      );
    }
    final readme = package.file('README.md');
    readme.writeAsStringSync(
      readme.readAsStringSync().replaceAll(
        '](../../',
        ']($repository/blob/main/',
      ),
    );
    packages[name] = package;
  }

  // 在临时 workspace 内按版本解析尚未上架的子包。发布清单不含本地路径。
  File(p.join(staging.path, 'pubspec.yaml')).writeAsStringSync(
    jsonEncode({
      'name': workspace['name'],
      'publish_to': 'none',
      'environment': workspace['environment'],
      'workspace': members,
    }),
  );
  final sorted = <ReleasePackage>[];
  final visiting = <String>{};
  void visit(ReleasePackage package) {
    if (sorted.contains(package)) return;
    if (!visiting.add(package.name)) {
      throw StateError('循环依赖 ${visiting.join(" -> ")} -> ${package.name}');
    }
    final manifest = package.file('pubspec.yaml');
    final editor = YamlEditor(manifest.readAsStringSync());
    editor.remove(['publish_to']);
    editor.update(['repository'], repository);
    for (final section in ['dependencies', 'dev_dependencies']) {
      final deps = package.spec[section] as Map? ?? {};
      for (final entry in deps.entries) {
        final name = entry.key as String;
        final value = entry.value;
        final dependency = packages[name];
        if (dependency == null) {
          if (value is Map &&
              (value.containsKey('path') || value.containsKey('git'))) {
            throw StateError('${package.name} 含未登记的非托管依赖 $name');
          }
          continue;
        }
        if (value is! Map || value['path'] != '../$name') {
          throw StateError('${package.name} 应通过 ../$name 引用内部包');
        }
        visit(dependency);
        editor.update([section, name], '^${dependency.version}');
      }
    }
    manifest.writeAsStringSync(editor.toString());
    visiting.remove(package.name);
    sorted.add(package);
  }

  final main = packages['stream_audio'];
  if (main == null) throw StateError('找不到主包 stream_audio');
  visit(main);
  if (sorted.length != packages.length) throw StateError('存在未被主包引用的工作区包');
  return sorted;
}

Future<int> _pub(ReleasePackage package, List<String> args) async {
  final process = await Process.start(
    'flutter',
    ['pub', 'publish', ...args],
    workingDirectory: package.directory.path,
    environment: {'PUB_HOSTED_URL': 'https://pub.dev'},
    mode: ProcessStartMode.inheritStdio,
    runInShell: Platform.isWindows,
  );
  return process.exitCode;
}

Future<void> runRelease(
  Directory root,
  List<String> args, {
  Future<int> Function(ReleasePackage, List<String>) pub = _pub,
}) async {
  final publish = args.isNotEmpty && args.first == '--publish';
  final selected = args.skip(1).toSet();
  if (publish
      ? selected.any((name) => name.startsWith('-'))
      : args.isNotEmpty && (args.length != 1 || args.first != '--dry-run')) {
    throw ArgumentError(
      '用法：dart run tool/publish.dart [--dry-run | --publish [包名 ...]]',
    );
  }
  if (publish && _git(root, ['status', '--porcelain']).isNotEmpty) {
    throw StateError('正式发布前需保持 Git 工作区干净');
  }
  final staging = Directory.systemTemp.createTempSync('stream_audio_release_');
  try {
    final packages = prepare(root, staging);
    final unknown = selected.difference(
      packages.map((pkg) => pkg.name).toSet(),
    );
    if (unknown.isNotEmpty) throw ArgumentError('未知包名 ${unknown.join(", ")}');
    stdout.writeln(
      packages.map((pkg) => '${pkg.name}@${pkg.version}').join(' -> '),
    );
    for (final package in packages) {
      if (await pub(package, const ['--dry-run']) != 0) {
        throw StateError('${package.name} 预演失败，未执行上传');
      }
    }
    stdout.writeln('${packages.length} 个包预演通过，尚未上传。');
    if (!publish) return;
    for (final package in packages) {
      if (selected.isNotEmpty && !selected.contains(package.name)) continue;
      if (await pub(package, const []) != 0) {
        throw StateError('${package.name} 发布中止，已上传的版本不会回滚');
      }
    }
  } finally {
    staging.deleteSync(recursive: true);
  }
}

Future<void> main(List<String> args) async {
  try {
    await runRelease(File.fromUri(Platform.script).parent.parent, args);
  } catch (error) {
    stderr.writeln(error);
    exitCode = 1;
  }
}
