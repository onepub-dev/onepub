@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../test_settings.dart';

/// Real CLI and Dart resolver against disposable loopback fixtures only.
void main() {
  final repo = Directory.current.absolute;
  late File executable;
  late Directory build;
  late Directory temp;
  late Directory a;
  late Directory b;
  late HttpServer server;
  late Map<String, String> environment;
  late String url;
  late String capability;
  late int capabilityRequests;
  late List<({String project, String admission, String path})> requests;

  setUpAll(() async {
    build = Directory.systemTemp.createTempSync('onepub-project-cli-build-');
    executable =
        File(p.join(build.path, Platform.isWindows ? 'onepub.exe' : 'onepub'));
    final compile = await Process.run(
        Platform.resolvedExecutable,
        [
          'compile',
          'exe',
          p.join(repo.path, 'bin', 'onepub.dart'),
          '-o',
          executable.path,
        ],
        workingDirectory: repo.path);
    expect(compile.exitCode, 0, reason: compile.stderr.toString());

    // Stand-in for the FVM dispatcher; the real Dart command still uses
    // the real SDK. This proves forwarding, not FVM's own implementation.
    final dispatcher = File(p.join(build.path, 'fvm_fixture.dart'))
      ..writeAsStringSync('''
import 'dart:io';
Future<void> main(List<String> args) async {
  final normal = args.length >= 3 && args[0] == 'dart' && args[1] == 'pub';
  final flutter = args.length == 3 && args[0] == 'flutter' && args[1] == 'pub' && args[2] == 'get';
  if (!normal && !flutter) exit(98);
  final child = await Process.start(Platform.environment['FIXTURE_DART']!,
      args.skip(1).toList(), mode: ProcessStartMode.inheritStdio);
  exit(await child.exitCode);
}
''');
    final fvmCompile = await Process.run(
        Platform.resolvedExecutable,
        [
          'compile',
          'exe',
          dispatcher.path,
          '-o',
          p.join(build.path, Platform.isWindows ? 'fvm.exe' : 'fvm'),
        ],
        workingDirectory: repo.path);
    expect(fvmCompile.exitCode, 0, reason: fvmCompile.stderr.toString());
  });

  tearDownAll(() => build.deleteSync(recursive: true));

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('onepub-project-cli-');
    addTearDown(() => temp.deleteSync(recursive: true));
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    url = assertSafeOnePubTestUrl('http://127.0.0.1:${server.port}',
        source: 'curated project CLI loopback fixture');
    final config = p.join(temp.path, 'config');
    final dartConfig = Platform.isMacOS
        ? p.join(temp.path, 'Library', 'Application Support', 'dart')
        : p.join(config, 'dart');
    Directory(dartConfig).createSync(recursive: true);
    final pathSeparator = Platform.isWindows ? ';' : ':';
    final inheritedPath = Platform.environment['PATH'] ?? '';
    environment = {
      // Override user-specific locations even if the invoking test runner has
      // different settings. Both Dart and the OnePub reader see the same store.
      'HOME': temp.path,
      'PATH': '${build.path}$pathSeparator$inheritedPath',
      'FIXTURE_DART': Platform.resolvedExecutable,
      'USERPROFILE': temp.path,
      'APPDATA': config,
      'LOCALAPPDATA': config,
      'XDG_CONFIG_HOME': config,
      '_PUB_TEST_CONFIG_DIR': dartConfig,
      'DART_SUPPRESS_ANALYTICS': 'true',
      'ONEPUB_PATH': p.join(temp.path, 'legacy-settings'),
      'PUB_CACHE': p.join(temp.path, 'cache'),
      'PUB_HOSTED_URL': '$url/not-a-project/',
      'PROJECT_TOKEN_A': 'synthetic-project-a-token',
      'PROJECT_TOKEN_B': 'synthetic-project-b-token',
      'LEGACY_TOKEN': 'synthetic-unrelated-token',
    };
    File(p.join(dartConfig, 'pub-tokens.json')).writeAsStringSync(jsonEncode({
      'version': 1,
      'hosted': [
        {'url': '$url/legacy/', 'env': 'LEGACY_TOKEN'},
      ],
    }));
    a = _newProject(temp, 'a');
    b = _newProject(temp, 'b');
    requests = [];
    capability = 'v1';
    capabilityRequests = 0;
    server.listen((request) async {
      final parts = request.uri.pathSegments;
      if (request.uri.path == '/api/status') {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({
          'body': {'message': 'Status normal', 'version': '7.2.0'}
        }));
        await request.response.close();
        return;
      }
      final project = parts.length >= 3 &&
              parts.first == 'p' &&
              parts[1] == 'org'
          ? parts[2]
          : parts.length >= 2 && parts.first == 'api' && parts[1] == 'legacy'
              ? 'legacy'
              : 'invalid';
      if (request.method == 'HEAD') {
        capabilityRequests++;
        expect(request.headers.value(HttpHeaders.authorizationHeader), isNull);
        expect(request.headers.value(HttpHeaders.cookieHeader), isNull);
        final response = request.response;
        if (capability == 'redirect') {
          response.statusCode = HttpStatus.temporaryRedirect;
          response.headers.set(HttpHeaders.locationHeader, '$url/p/org/b/');
        } else if (capability == 'missing') {
          response.statusCode = HttpStatus.notFound;
        } else {
          response.statusCode = HttpStatus.noContent;
          if (capability != 'absent') {
            response.headers.set('OnePub-Project-Protocol', capability);
          }
        }
        await response.close();
        return;
      }
      final expected = switch (project) {
        'a' => 'Bearer synthetic-project-a-token',
        'b' => 'Bearer synthetic-project-b-token',
        'legacy' => 'Bearer synthetic-legacy-secret',
        _ => '',
      };
      final authorised = expected.isNotEmpty &&
          request.headers.value(HttpHeaders.authorizationHeader) == expected;
      requests.add((
        project: project,
        admission: authorised ? 'ok' : 'denied',
        path: request.uri.path
      ));
      final response = request.response;
      if (!authorised) {
        response.statusCode = HttpStatus.unauthorized;
      } else {
        final metadata = request.uri.path.contains('/api/packages/');
        final name = metadata
            ? parts[parts.indexOf('packages') + 1]
            : parts.last.split('-').first;
        final version = name == 'same_version_fixture' || project == 'a'
            ? '1.0.0'
            : '2.0.0';
        final prefix = project == 'legacy' ? 'api/legacy' : 'p/org/$project';
        final package = {
          'version': version,
          'pubspec': {
            'name': name,
            'version': version,
            'environment': {'sdk': '>=3.5.0 <4.0.0'},
          },
          'archive_url': '$url/$prefix/archives/$name-$version.tar.gz',
        };
        if (request.uri.path.endsWith('/advisories')) {
          response.headers.contentType = ContentType.json;
          response.write(jsonEncode({'advisories': <Object>[]}));
        } else if (metadata &&
            const {'curated_fixture', 'same_version_fixture'}.contains(name)) {
          response.headers.contentType = ContentType.json;
          response.write(jsonEncode({
            'name': name,
            'latest': package,
            'versions': [package]
          }));
        } else if (request.uri.path
            .endsWith('/archives/$name-$version.tar.gz')) {
          response.headers.contentType = ContentType.binary;
          response.add(_packageArchive(name, version, project));
        } else {
          response.statusCode = HttpStatus.notFound;
        }
      }
      await response.close();
    });
  });

  Future<ProcessResult> cli(Directory project, List<String> arguments) =>
      Process.run(executable.path, ['--dev', ...arguments],
          workingDirectory: project.path, environment: environment);

  Future<void> configure(Directory project, String id,
      {bool fvm = false}) async {
    final hostedUrl = '$url/p/org/$id/';
    final linked =
        await cli(project, ['project', 'link', id, '--hosted-url', hostedUrl]);
    expect(linked.exitCode, 0, reason: linked.stderr.toString());
    final installed = await cli(project, [
      'project',
      'token',
      '--hosted-url',
      hostedUrl,
      '--env-var',
      'PROJECT_TOKEN_${id.toUpperCase()}',
      if (fvm) '--fvm',
    ]);
    expect(installed.exitCode, 0, reason: installed.stderr.toString());
    expect(installed.stdout.toString(), isNot(contains('synthetic-project-')));
  }

  test('concurrent project resolution using real Dart and shared cache',
      () async {
    await configure(a, 'a');
    await configure(b, 'b', fvm: true);
    final results = await Future.wait([
      cli(a, ['run', '--', 'dart', 'pub', 'get']),
      cli(b, ['run', '--', 'fvm', 'flutter', 'pub', 'get'])
    ]);
    for (final result in results) {
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    }
    final aLock = File(p.join(a.path, 'pubspec.lock')).readAsStringSync();
    final bLock = File(p.join(b.path, 'pubspec.lock')).readAsStringSync();
    expect(aLock, contains('version: "1.0.0"'));
    expect(aLock, contains('$url/p/org/a'));
    expect(bLock, contains('version: "2.0.0"'));
    expect(bLock, contains('$url/p/org/b'));
    expect(
        requests
            .where((r) => r.path.contains('/archives/'))
            .map((r) => r.project),
        unorderedEquals(['a', 'a', 'b', 'b']));
    expect(_packageIdentity(a), contains('identity = "a"'));
    expect(_packageIdentity(b), contains('identity = "b"'));
    final tokens = jsonDecode(
        File(p.join(environment['_PUB_TEST_CONFIG_DIR']!, 'pub-tokens.json'))
            .readAsStringSync()) as Map<String, dynamic>;
    final legacy = (tokens['hosted'] as List<dynamic>)
        .whereType<Map<String, dynamic>>()
        .singleWhere((entry) => entry['url'] == '$url/legacy/');
    expect(legacy, {'url': '$url/legacy/', 'env': 'LEGACY_TOKEN'});
    expect(requests.every((r) => r.admission == 'ok'), isTrue);
    expect(Directory(environment['ONEPUB_PATH']!).existsSync(), isFalse);
    expect(environment['PUB_HOSTED_URL'], '$url/not-a-project/');

    final ide = await cli(a, ['project', 'vscode']);
    expect(ide.exitCode, 0, reason: ide.stderr.toString());
    final settings = File(p.join(a.path, '.vscode', 'settings.json'));
    expect(jsonDecode(settings.readAsStringSync()), {
      'dart.env': {'PUB_HOSTED_URL': '$url/p/org/a/'},
    });
    expect(
        File(p.join(b.path, '.vscode', 'settings.json')).existsSync(), isFalse);
    expect(settings.readAsStringSync(), isNot(contains('synthetic-project-')));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('missing project credential and malformed CLI usage fail closed',
      () async {
    final linked =
        await cli(a, ['project', 'link', 'a', '--hosted-url', '$url/p/org/a/']);
    expect(linked.exitCode, 0);
    final run = await cli(a, ['run', '--', 'dart', 'pub', 'get']);
    expect(run.exitCode, isNot(0));
    expect(requests, isEmpty);
    final malformed = await cli(a, ['project', 'missing-subcommand']);
    expect(malformed.exitCode, isNot(0));
    expect(requests, isEmpty);
  });

  test('unchanged legacy CLI commands do not negotiate project capability',
      () async {
    capability = 'absent';
    final legacy = Directory(p.join(temp.path, 'ordinary'))..createSync();
    final pubspec = File(p.join(legacy.path, 'pubspec.yaml'))
      ..writeAsStringSync('''
name: ordinary
version: 0.0.1
environment:
  sdk: '>=3.5.0 <4.0.0'
''');
    final settings = File(p.join(environment['ONEPUB_PATH']!, 'onepub.yaml'))
      ..createSync(recursive: true)
      ..writeAsStringSync('''
version: 1
onepubUrl: $url
organisationId: legacy
organisationName: Ordinary
operatorEmail: sample@example.test
''');
    final tokens =
        File(p.join(environment['_PUB_TEST_CONFIG_DIR']!, 'pub-tokens.json'))
          ..writeAsStringSync(jsonEncode({
            'version': 1,
            'hosted': [
              {'url': '$url/api/legacy/', 'token': 'synthetic-legacy-secret'},
              {'url': '$url/legacy/', 'env': 'LEGACY_TOKEN'}
            ]
          }));
    final before = settings.readAsStringSync();
    final preTokens = tokens.readAsStringSync();
    final origPubspec = pubspec.readAsStringSync();
    final exported = File(p.join(temp.path, 'export.yaml'));
    Future<ProcessResult> legacyCli(List<String> arguments) =>
        Process.run(executable.path, arguments,
            workingDirectory: legacy.path, environment: environment);
    for (final args in [
      ['--help'],
      ['login', '--help'],
      ['login', 'trusted', '--help'],
      ['doctor', '--help'],
      ['export', '--help'],
      ['import', '--help'],
      ['logout', '--help'],
      ['pub', '--help'],
      ['pub', 'add', '--help'],
      ['pub', 'private', '--help'],
      ['pub', 'global', 'activate', '--help'],
      ['pub', 'global', 'deactivate', '--help'],
      ['export', '--file', exported.path],
    ]) {
      final result = await legacyCli(args);
      expect(result.exitCode, 0, reason: 'Legacy command: $args');
      expect(result.stderr.toString(), isNot(contains('curation protocol')));
    }
    expect(exported.readAsStringSync(), contains('synthetic-legacy-secret'));
    expect(pubspec.readAsStringSync(), origPubspec);
    expect(requests, isEmpty);
    expect(capabilityRequests, 0);
    expect(settings.readAsStringSync(), before);
    expect(tokens.readAsStringSync(), preTokens);
    final private = await legacyCli(['pub', 'private']);
    expect(private.exitCode, 0, reason: private.stderr.toString());
    expect(pubspec.readAsStringSync(), contains('$url/api/legacy/'));
    final added = await legacyCli(['pub', 'add', 'curated_fixture']);
    expect(added.exitCode, 0, reason: added.stderr.toString());
    expect(pubspec.readAsStringSync(), contains('$url/api/legacy/'));
    expect(capabilityRequests, 0);
    expect(requests.where((r) => r.project == 'legacy' && r.admission == 'ok'),
        isNotEmpty);
    expect(settings.readAsStringSync(), before);
    expect(tokens.readAsStringSync(), preTokens);
    expect(Directory(p.join(legacy.path, '.vscode')).existsSync(), isFalse);
    expect(
        File(p.join(legacy.path, 'onepub.project.yaml')).existsSync(), isFalse);
    expect(environment['PUB_HOSTED_URL'], '$url/not-a-project/');
  });

  test('unsupported old or downgraded server fails closed without writes',
      () async {
    final hosted = '$url/p/org/a/';
    final link = ['project', 'link', 'a', '--hosted-url', hosted];
    for (final version in ['absent', 'v2', 'missing', 'redirect']) {
      capability = version;
      final result = await cli(a, link);
      expect(result.exitCode, isNot(0));
      expect(File(p.join(a.path, 'onepub.project.yaml')).existsSync(), isFalse);
    }
    expect(capabilityRequests, 4);
    expect(requests, isEmpty);
    capability = 'v1';
    await configure(a, 'a');
    final tokens =
        File(p.join(environment['_PUB_TEST_CONFIG_DIR']!, 'pub-tokens.json'));
    final before = tokens.readAsStringSync();
    capability = 'absent';
    final denied = await cli(a, [
      'project',
      'token',
      '--hosted-url',
      hosted,
      '--env-var',
      'PROJECT_TOKEN_B'
    ]);
    expect(denied.exitCode, isNot(0));
    expect(tokens.readAsStringSync(), before);
    expect((await cli(a, ['project', 'vscode'])).exitCode, isNot(0));
    expect(
        File(p.join(a.path, '.vscode', 'settings.json')).existsSync(), isFalse);
    expect(
        (await cli(a, ['run', '--', 'dart', 'pub', 'get'])).exitCode, isNot(0));
    expect(File(p.join(a.path, 'pubspec.lock')).existsSync(), isFalse);
    expect(requests, isEmpty);
    final checked = capabilityRequests;
    expect((await cli(a, ['project', 'status'])).exitCode, 0);
    expect(capabilityRequests, checked);
  });

  test('child arguments and failure status are propagated, not shell expanded',
      () async {
    await configure(a, 'a');
    File(p.join(a.path, 'probe.dart')).writeAsStringSync('''
import 'dart:io';
void main(List<String> args) {
  if (args.length != 2 || args[0] != 'login' || args[1] != 'x;y') exit(2);
  if (Platform.environment['PUB_HOSTED_URL'] != '$url/p/org/a/') exit(3);
  exit(27);
}
''');
    final offline =
        await cli(a, ['run', '--', 'dart', 'pub', 'get', '--offline']);
    expect(offline.exitCode, isNot(0));
    expect(requests, isEmpty);
    final result = await cli(a, [
      'run',
      '--',
      Platform.resolvedExecutable,
      'probe.dart',
      'login',
      'x;y'
    ]);
    expect(result.exitCode, 27, reason: '${result.stdout}\n${result.stderr}');
  });
}

Directory _newProject(Directory root, String id) {
  final directory = Directory(p.join(root.path, 'project_$id'))..createSync();
  File(p.join(directory.path, 'pubspec.yaml')).writeAsStringSync('''
name: project_$id
version: 0.0.1
environment:
  sdk: '>=3.5.0 <4.0.0'
dependencies:
  curated_fixture: any
  same_version_fixture: any
''');
  return directory;
}

String _packageIdentity(Directory project) {
  final config =
      File(p.join(project.path, '.dart_tool', 'package_config.json'));
  final decoded = jsonDecode(config.readAsStringSync()) as Map<String, dynamic>;
  final packages =
      (decoded['packages'] as List<dynamic>).whereType<Map<String, dynamic>>();
  final entry =
      packages.singleWhere((e) => e['name'] == 'same_version_fixture');
  final packageRoot =
      Directory.fromUri(config.uri.resolve(entry['rootUri'] as String));
  return File(p.join(packageRoot.path, 'lib', 'same_version_fixture.dart'))
      .readAsStringSync();
}

List<int> _packageArchive(String name, String version, String project) {
  final archive = Archive()
    ..addFile(ArchiveFile.string('pubspec.yaml', '''
name: $name
version: $version
environment:
  sdk: '>=3.5.0 <4.0.0'
'''))
    ..addFile(ArchiveFile.string(
        'lib/$name.dart', 'String identity = "$project";\n'));
  return const GZipEncoder().encode(TarEncoder().encode(archive));
}
