import 'dart:convert';
import 'dart:io';

import 'package:onepub/src/commands/project.dart';
import 'package:onepub/src/exceptions.dart';
import 'package:onepub/src/project/project_context.dart';
import 'package:onepub/src/project/vscode_settings.dart';
import 'package:onepub/src/token_store/credential.dart';
import 'package:onepub/src/token_store/token_store.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

void main() {
  late Directory temp;
  late Directory package;
  const url = 'http://127.0.0.1:9876/p/org/project-a/';

  setUp(() {
    temp = Directory.systemTemp.createTempSync('onepub-project-unit-');
    addTearDown(() => temp.deleteSync(recursive: true));
    package = Directory(p.join(temp.path, 'package'))..createSync();
    File(p.join(package.path, 'pubspec.yaml')).writeAsStringSync('name: a\n');
  });

  ProjectContext link() => ProjectContext.link(package,
      projectId: 'project-a', hostedUrl: url, dev: true);

  test('Windows batch wrapper rejects shell metacharacters and ambiguous args',
      () {
    const launcher = r'C:\Program Files\flutter\bin\flutter.bat';
    expect(() => validateWindowsBatchInvocation(launcher, ['pub', 'get']),
        returnsNormally);
    for (final argument in [
      'a&b',
      'a|b',
      '%PATH%',
      '!VAR!',
      'a>b',
      'a<b',
      'a^b',
      'a b',
      '(a)',
      'a"b',
      'a\nb',
      ''
    ]) {
      expect(() => validateWindowsBatchInvocation(launcher, ['pub', argument]),
          throwsA(isA<ExitException>()),
          reason: argument);
    }
  });

  test('local link preserves exact stable URL and stores no token', () {
    final context = link();
    final config = File(p.join(package.path, ProjectContext.filename));
    expect(p.basename(config.path), 'onepub.project.yaml');
    expect(loadYaml(config.readAsStringSync()), {
      'version': 1,
      'projectId': 'project-a',
      'hostedUrl': url,
    });
    final nested = Directory(p.join(package.path, 'lib'))..createSync();
    expect(ProjectContext.load(nested, dev: true).hostedUrl, context.hostedUrl);
    expect(link().hostedUrl, context.hostedUrl);
    expect(
        () => ProjectContext.link(package,
            projectId: 'project-b',
            hostedUrl: 'http://127.0.0.1:9876/p/org/project-b/',
            dev: true),
        throwsA(isA<ExitException>()));
    expect(config.readAsStringSync(), isNot(contains('project-b')));
  });

  test('preserves YAML scalar-like project IDs as strings', () {
    ProjectContext.link(package,
        projectId: '001',
        hostedUrl: 'http://127.0.0.1:9876/p/org/001/',
        dev: true);
    expect(ProjectContext.load(package, dev: true).projectId, '001');
  });

  test('nested package does not inherit a containing project’s link', () {
    link();
    final child = Directory(p.join(package.path, 'nested'))..createSync();
    File(p.join(child.path, 'pubspec.yaml')).writeAsStringSync('name: b\n');
    expect(() => ProjectContext.load(child, dev: true),
        throwsA(isA<ExitException>()));
  });

  test('reject dangerous or ambiguous hosted URLs without using them', () {
    for (final value in [
      'http://onepub.dev/p/org/project-a/',
      'https://onepub.dev.evil.example/p/org/project-a/',
      'https://onepub.dev@evil.example/p/org/project-a/',
      'https://onepub.dev/p/org/project-a/?token=secret',
      'https://onepub.dev/p/org/project-a/#x',
      'https://onepub.dev/p/org/PROJECT-A/',
      'https://onepub.dev/p/org/project-a/child',
      'https://onepub.dev/p/org/../org/project-a/',
      'https://onepub.dev/p/org/%70roject-a/',
      'https://onepub.dev/p//org/project-a/',
      'https://onepub.dev/p/org/project-a/../project-a/',
      'https://onepub.dev:1234/p/org/project-a/',
      'http://127.0.0.2:9876/p/org/project-a/',
    ]) {
      expect(() => ProjectContext.checkHostedUrl(value, 'project-a', dev: true),
          throwsA(isA<ExitException>()),
          reason: value);
    }
    expect(() => ProjectContext.checkHostedUrl(url, 'project-a', dev: false),
        throwsA(isA<ExitException>()));
    // These validate syntax only; no request is performed.
    expect(
        ProjectContext.checkHostedUrl(
                'https://onepub.dev/p/org/project-a', 'project-a',
                dev: false)
            .toString(),
        'https://onepub.dev/p/org/project-a/');
  });

  test('reject token-bearing or unsupported project files', () {
    link();
    final file = File(p.join(package.path, ProjectContext.filename))
      ..writeAsStringSync('token: synthetic-should-not-be-read\n',
          mode: FileMode.append);
    expect(() => ProjectContext.load(package, dev: true),
        throwsA(isA<ExitException>()));
    file.writeAsStringSync('projectId: [synthetic-should-not-be-read');
    expect(
        () => ProjectContext.load(package, dev: true),
        throwsA(isA<ExitException>().having((e) => e.message, 'message',
            isNot(contains('synthetic-should-not-be-read')))));
  });

  test('credentials must be exact and never inherited from another project',
      () async {
    final context = link();
    final store = TokenStore(p.join(temp.path, 'dart-config'));
    final other = Uri.parse('http://127.0.0.1:9876/p/org/project-b/');
    await store.addCredential(Credential.token(other, 'synthetic-b'));
    expect(await context.exactCredential(store: store), isNull);
    await expectLater(
        context.requireCredential(store: store), throwsA(isA<ExitException>()));
    await store
        .addCredential(Credential.token(context.hostedUrl, 'synthetic-a'));
    await context.requireCredential(store: store);
    expect((await store.credentials).length, 2);
    final broad = Uri.parse('http://127.0.0.1:9876/p/org/');
    await store.addCredential(Credential.token(broad, 'synthetic-broad'));
    await expectLater(
        context.requireCredential(store: store), throwsA(isA<ExitException>()));
    await store.removeCredential(broad);
    await store.addCredential(Credential.token(
        Uri.parse('${context.hostedUrl}api/'), 'synthetic-descendant'));
    await expectLater(
        context.requireCredential(store: store), throwsA(isA<ExitException>()));
  });

  test('VS Code JSONC edit preserves comments and FVM path', () {
    final context = link();
    final settings = Directory(p.join(package.path, '.vscode'))..createSync();
    final file = File(p.join(settings.path, 'settings.json'));
    const before = '''
{
  // FVM selects the SDK, not the package repository.
  "dart.flutterSdkPath": ".fvm/flutter_sdk",
  "dart.env": {
    "EXISTING": "//not-a-comment", /* keep this too */
  },
  "editor.formatOnSave": true,
}
''';
    file.writeAsStringSync(before);
    configureVsCode(context);
    final content = file.readAsStringSync();
    expect(content, contains('"PUB_HOSTED_URL": "$url"'));
    expect(content, contains('"dart.flutterSdkPath": ".fvm/flutter_sdk"'));
    expect(content, contains('/* keep this too */'));
    expect(content, contains('"EXISTING": "//not-a-comment"'));
    expect(content, contains('// FVM selects the SDK'));
    configureVsCode(context);
    expect(file.readAsStringSync(), content);
  });

  test('VS Code settings reject conflicts, repeated keys and malformed JSONC',
      () {
    final context = link();
    final directory = Directory(p.join(package.path, '.vscode'))..createSync();
    final file = File(p.join(directory.path, 'settings.json'));
    for (final original in [
      '{"dart.env": {"PUB_HOSTED_URL": "different"}}',
      '{"dart.env": {"pub_hosted_url": "different"}}',
      '{"dart.env": {}, "dart.env": {}}',
      '{"dart.env": [],}',
      '{"dart.env": {"OTHER": "private"}',
      '{"dart.env": /* incomplete comment',
    ]) {
      file.writeAsStringSync(original);
      expect(() => configureVsCode(context), throwsA(isA<ExitException>()));
      expect(file.readAsStringSync(), original);
    }
  });

  test('refuse a symlinked IDE destination without altering its target', () {
    final context = link();
    final directory = Directory(p.join(package.path, '.vscode'))..createSync();
    final outside = File(p.join(temp.path, 'untouched.json'))
      ..writeAsStringSync('{"doNotChange": true}');
    Link(p.join(directory.path, 'settings.json')).createSync(outside.path);
    expect(() => configureVsCode(context), throwsA(isA<ExitException>()));
    expect(outside.readAsStringSync(), '{"doNotChange": true}');
  },
      skip: Platform.isWindows
          ? 'Windows symlinks may require privileges.'
          : false);

  test('new VS Code config uses only a nonsecret hosted URL', () {
    final context = link();
    configureVsCode(context);
    final file = File(p.join(package.path, '.vscode', 'settings.json'));
    expect(jsonDecode(file.readAsStringSync()), {
      'dart.env': {'PUB_HOSTED_URL': url},
    });
  });
}
