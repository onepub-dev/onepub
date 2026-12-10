#! /usr/bin/env dcli

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:dcli/posix.dart' as dcli;
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';

import '../test/fixture_oauth.dart';
import 'beta_fixture_credentials.dart';
import 'beta_ready_watch.dart' as readiness;
import 'pen_test_target.dart';

/// One entry point for repeatable beta assessments. Never schedules a run.
Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption(
      'target',
      defaultsTo: 'https://beta.onepub.dev',
      help: 'OnePub test server origin, including optional port.',
    )
    ..addFlag('help', abbr: 'h', negatable: false)
    ..addOption('output', help: 'Override the new private evidence directory.')
    ..addOption('version', help: 'Require this exact deployed version.')
    ..addFlag(
      'packages',
      defaultsTo: true,
      help: 'Include disposable archive tests; requires activation.',
    )
    ..addFlag(
      'stress',
      defaultsTo: true,
      help: 'End with 1,000 homepage requests at concurrency 10.',
    );
  final options = parser.parse(arguments);
  if (options['help'] as bool) {
    print(
      'Usage: ./tool/pen_test.dart --version=X.Y.Z '
      '[--target=URL] [--output=NEW_DIRECTORY] '
      '[--no-packages] [--no-stress]\n${parser.usage}\n'
      'Default target: https://beta.onepub.dev. Redirects stay disabled.\n'
      'Exit: 0 selected checks passed; 2 review needed; '
      '3 blocked or incomplete. See report.json for coverage limits.',
    );
    return;
  }
  selectPenTestTarget(options['target'] as String);
  final expected = options['version'] as String?;
  if (expected == null || expected.isEmpty) {
    throw ArgumentError(
      '--version must specify the expected deployed version.',
    );
  }
  Version.parse(expected);
  final runId = DateTime.now().toUtc().microsecondsSinceEpoch.toRadixString(36);
  final output = options['output'] as String?;
  if (output != null && output.isEmpty) {
    throw ArgumentError('--output must name a new evidence directory.');
  }
  final directory = Directory(
    p.absolute(
      output ?? p.join(Directory.systemTemp.path, 'onepub-pentest-$runId'),
    ),
  );
  if (FileSystemEntity.typeSync(directory.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw ArgumentError('Evidence directory already exists; use a new one.');
  }
  directory.createSync(recursive: true);
  dcli.chmod(directory.path, permission: '700');
  print('Evidence directory: ${directory.path}');
  final root = p.dirname(p.dirname(Platform.script.toFilePath()));
  final runner = PenTestRunner(root, directory, runId)..save();
  FixtureOAuthBroker? fixtureBroker;
  Directory? privateTokens;
  try {
    final version = await targetVersion();
    runner.version = version;
    if (version != expected) {
      throw PenTestPreflightException(
        'Expected version $expected but target reports $version. '
        'Deploy the expected build or rerun with the deployed version.',
      );
    }
    print('Pen test $runId: ${penTestTarget.url}, version $version');
    if (penTestTarget.url == 'https://beta.onepub.dev' &&
        !Platform.environment.containsKey(FixtureOAuth.authorizationKey) &&
        !Platform.environment.containsKey(FixtureOAuth.brokerKey)) {
      final name = 'onepub_staging_test_${runId}_assessment';
      final Map<String, dynamic> authorization;
      try {
        authorization = await issueBetaAssessmentCredentials(
          penTestTarget.url,
          name,
        );
      } on BetaFixtureCredentialFailure catch (failure) {
        throw PenTestPreflightException(failure.action);
      }
      privateTokens = await Directory.systemTemp.createTemp(
        'onepub-assessment-',
      );
      dcli.chmod(privateTokens.path, permission: '700');
      await storeAssessmentToken(
        privateTokens.path,
        penTestTarget.url,
        authorization['obfuscatedId'] as String,
        authorization['onepubToken'] as String,
      );
      fixtureBroker = await FixtureOAuth.startHarness(
        penTestTarget.url,
        authorization: authorization,
      );
      runner.childEnvironment = fixtureBroker.workerEnvironment(
        Platform.environment,
      )..['_PUB_TEST_CONFIG_DIR'] = privateTokens.path;
    } else if (Platform.environment.containsKey(
      FixtureOAuth.authorizationKey,
    )) {
      fixtureBroker = await FixtureOAuth.startHarness(penTestTarget.url);
      runner.childEnvironment = fixtureBroker.workerEnvironment(
        Platform.environment,
      );
    }
    if (penTestTarget.url == 'https://beta.onepub.dev') {
      if (!await runner.run('activation', 'beta_ready_watch.dart', [
        '--version=$version',
        '--minutes=1',
        '--interval-seconds=15',
      ])) {
        throw const PenTestPreflightException(
          'Test endpoint activation failed. On the beta host run '
          '`sudo /opt/onepub/op-enable-test-endpoint` and choose 1 to enable '
          'the test window, then rerun the pen test. If the command says '
          'TEST_ENDPOINTS_ENABLED is false, the beta operator must enable it '
          'in the installed beta configuration first. Check activation.log '
          'for the HTTP status.',
        );
      }
    }
    await runner.run('security', 'beta_pentest.dart', [
      '--security',
      '--authenticated',
    ]);
    await runner.run('surface', 'beta_surface_paths.dart', []);
    await runner.run('search', 'beta_search_inputs.dart', []);
    await runner.run('lookup', 'beta_injection_inputs.dart', []);
    if (options['packages'] as bool) {
      if (fixtureBroker != null ||
          Platform.environment.containsKey(FixtureOAuth.brokerKey)) {
        await runner.packages();
      } else {
        runner.record(
          'packages',
          'blocked',
          detail: 'Fixture OAuth authorization is required for package '
              'creation and cleanup.',
        );
      }
    }
    if (options['stress'] as bool) {
      if (runner.results.any((result) => result['status'] == 'blocked')) {
        runner.record(
          'stress',
          'blocked',
          detail: 'Earlier checks are incomplete; stress was not run.',
        );
      } else {
        if (await targetVersion() != version) {
          throw StateError('Target version changed before stress tests.');
        }
        await runner.run('stress', 'beta_pentest.dart', [
          '--stress',
          '--requests=1000',
          '--concurrency=10',
        ]);
      }
    }
    if (await targetVersion() != version) {
      runner.record(
        'postflight',
        'blocked',
        detail: 'Deployed version changed during the assessment.',
      );
    } else {
      runner.record('postflight', 'passed');
    }
  } on PenTestPreflightException catch (error) {
    runner.record('assessment', 'blocked', detail: error.detail);
    print('Action: ${error.detail}');
  } catch (error) {
    // Exception text may contain credentials. Keep only the type.
    runner.record('assessment', 'blocked', detail: '${error.runtimeType}');
  } finally {
    await fixtureBroker?.close();
    await privateTokens?.delete(recursive: true);
    runner
      ..finished = DateTime.now().toUtc().toIso8601String()
      ..save();
    exitCode = penTestExitCode(runner.results);
    print('Report: ${p.join(directory.path, 'report.json')} (exit $exitCode)');
  }
}

int penTestExitCode(List<Map<String, Object?>> results) {
  if (results.any((result) => result['status'] == 'blocked')) {
    return 3;
  }
  return results.any((result) => result['status'] != 'passed') ? 2 : 0;
}

/// Contains only runner-constructed diagnostic text, never response bodies.
class PenTestPreflightException implements Exception {
  const PenTestPreflightException(this.detail);

  final String detail;
}

Future<String> targetVersion() async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final response = await readiness.check(client, '/api/status');
    if (response.statusCode != 200) {
      throw PenTestPreflightException(
        'GET /api/status returned HTTP ${response.statusCode}. '
        'Ask the target operator to check the deployment and status endpoint.',
      );
    }
    final version = tryParseStatusVersion(response.body);
    if (version == null) {
      throw const PenTestPreflightException(
        'GET /api/status returned HTTP 200 without a valid version. '
        'Ask the target operator to check the status response and build.',
      );
    }
    return version.toString();
  } on SocketException {
    throw const PenTestPreflightException(
      'Could not connect to /api/status. Check target reachability and '
      'ask the target operator to check the deployment.',
    );
  } on TimeoutException {
    throw const PenTestPreflightException(
      'Timed out checking /api/status. Ask the target operator to check '
      'target health and network access.',
    );
  } finally {
    client.close(force: true);
  }
}

Version? tryParseStatusVersion(String body) {
  try {
    return readiness.versionFromStatus(body);
  } on FormatException {
    return null;
  }
}

class PenTestRunner {
  PenTestRunner(
    this.root,
    this.directory,
    this.runId, {
    this.timeout = const Duration(minutes: 10),
  });

  final String root;
  final Directory directory;
  final String runId;
  final Duration timeout;
  final String started = DateTime.now().toUtc().toIso8601String();
  final results = <Map<String, Object?>>[];
  String? version;
  String? finished;
  Map<String, String> childEnvironment = Map.of(Platform.environment)
    ..remove(FixtureOAuth.authorizationKey);

  void record(String name, String status, {String? detail, int? code}) {
    results.add({
      'case': name,
      'status': status,
      'exitCode': code,
      'detail': detail,
      'time': DateTime.now().toUtc().toIso8601String(),
    });
    save();
    print('$name: $status');
  }

  void save() {
    final temporary = File(p.join(directory.path, 'report.json.tmp'))
      ..writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert({
          'schemaVersion': 1,
          'target': penTestTarget.url,
          'runId': runId,
          'version': version,
          'started': started,
          'finished': finished,
          'results': results,
          'coverageLimits': [
            'Only listed cases ran; this is not a complete security audit.',
            'Organisation/role/token suites require the separate isolated provisioning harness.',
            'Browser, XSS, payment and JWKS tests need separate fixtures.',
            'HTTP search responses do not establish search result isolation.',
          ],
        }),
        flush: true,
      );
    dcli.chmod(temporary.path, permission: '600');
    temporary.renameSync(p.join(directory.path, 'report.json'));
  }

  Future<bool> run(String name, String script, List<String> arguments) async {
    final log = File(p.join(directory.path, '$name.log'))..createSync();
    dcli.chmod(log.path, permission: '600');
    final sink = log.openWrite();
    Process? process;
    StreamSubscription<List<int>>? outputSubscription;
    StreamSubscription<List<int>>? errorSubscription;
    try {
      process = await Process.start(
        'setsid',
        [p.join(root, 'tool', script), ...arguments],
        workingDirectory: root,
        includeParentEnvironment: false,
        environment: {
          ...childEnvironment,
          'ONEPUB_PENTEST_RUN_ID': runId,
          'ONEPUB_PENTEST_TARGET': penTestTarget.url,
        },
      );
      // Drain both streams while retaining bounded logs.
      var retained = 0;
      void capture(List<int> bytes) {
        final available = 1024 * 1024 - retained;
        if (available > 0) {
          final portion = bytes.take(available).toList();
          sink.add(portion);
          retained += portion.length;
        }
      }

      final stdoutDone = Completer<void>();
      final stderrDone = Completer<void>();
      outputSubscription = process.stdout.listen(
        capture,
        onDone: stdoutDone.complete,
        onError: stdoutDone.completeError,
      );
      errorSubscription = process.stderr.listen(
        capture,
        onDone: stderrDone.complete,
        onError: stderrDone.completeError,
      );
      final code = await process.exitCode.timeout(timeout);
      await Future.wait([stdoutDone.future, stderrDone.future])
          .timeout(const Duration(seconds: 10));
      record(
        name,
        code == 0 ? 'passed' : (code == 2 ? 'review' : 'blocked'),
        code: code,
        detail: '$name.log',
      );
      return code == 0;
    } catch (error) {
      if (process != null) {
        // Kill the group, including any DCli compiler/runner descendants,
        // before attempting recovery cleanup in the parent.
        await Process.run('/bin/kill', ['-KILL', '--', '-${process.pid}']);
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
      }
      record(name, 'blocked', detail: '${error.runtimeType}; $name.log');
      return false;
    } finally {
      await outputSubscription?.cancel();
      await errorSubscription?.cancel();
      await sink.close();
    }
  }

  Future<void> packages() async {
    if (!await run('activation', 'beta_ready_watch.dart', [
      '--version=$version',
      '--minutes=1',
      '--interval-seconds=15',
    ])) {
      record('packages', 'blocked', detail: 'Test activation unavailable.');
      return;
    }
    for (final fixture in [
      'traversal',
      'symlink',
      'duplicate_pubspec',
      'oversized_readme',
    ]) {
      final package = 'onepub_staging_test_${runId}_$fixture';
      final fixtures = p.join(directory.path, fixture);
      if (!await run('generate_$fixture', 'beta_archive_fixtures.dart', [
        '--output=$fixtures',
        '--package=$package',
      ])) {
        return;
      }
      // Persist recovery identity before any network mutation.
      record('fixture_$fixture', 'passed', detail: 'package=$package');
      var cleaned = false;
      try {
        await run('archive_$fixture', 'beta_archive_upload.dart', [
          '--file=${p.join(fixtures, '$fixture.tar.gz')}',
          '--package=$package',
          '--expect=reject',
        ]);
      } finally {
        // The uploader also cleans up; this recovers child failure/timeouts.
        cleaned = await run('cleanup_$fixture', 'beta_archive_upload.dart', [
          '--cleanup-only',
          '--package=$package',
        ]);
      }
      if (!cleaned) {
        record(
          'packages',
          'blocked',
          detail: 'Cleanup incomplete for $package; stop and recover.',
        );
        return;
      }
    }
  }
}
