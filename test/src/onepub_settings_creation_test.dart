import 'dart:io';

import 'package:dcli_core/dcli_core.dart';
import 'package:onepub/src/onepub_settings.dart';
import 'package:path/path.dart' as p;
import 'package:settings_yaml/settings_yaml.dart';
import 'package:test/test.dart';

import '../test_settings.dart';

/// Check the actual file's native access policy, not only whether save returns.
Future<Object> _accessPolicy(File file) async {
  if (!Platform.isWindows) {
    return file.statSync().mode & 0x1ff;
  }
  final result = await Process.run(
    'powershell.exe',
    [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      r'(Get-Acl -LiteralPath $env:ONEPUB_TEST_SETTINGS_FILE).Sddl',
    ],
    environment: {'ONEPUB_TEST_SETTINGS_FILE': file.path},
  );
  expect(result.exitCode, 0, reason: result.stderr.toString());
  return result.stdout.toString().trim();
}

Future<void> _expectProtected(File file) async {
  final policy = await _accessPolicy(file);
  if (Platform.isWindows) {
    // SettingsYaml uses an exclusive protected owner-rights grant. Windows
    // may normalize the AUTO_INHERITED bit during replacement but must not
    // introduce any other ACE or remove the protection flag.
    expect(policy, matches(RegExp(r'D:P(?:AI)?\(A;;FA;;;OW\)(?:S:.*)?$')));
  } else {
    expect(policy, 0x180); // 0600
  }
}

void main() {
  late Directory temp;
  late Map<String, String> environment;
  late File file;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('onepub-fresh-settings-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final settings = p.join(temp.path, 'settings');
    file = File(p.join(settings, OnePubSettings.defaultSettingsFilename));
    environment = {
      OnePubSettings.onepubPathEnvKey: settings,
      'HOME': temp.path,
      'APPDATA': temp.path,
      'USERPROFILE': temp.path,
    };
  });

  test('fresh install writes version and configuration into protected file',
      () async {
    expect(file.existsSync(), isFalse);
    await withEnvironment(() async {
      await OnePubSettings.install(dev: false);
      final settings = SettingsYaml.load(pathToSettings: file.path);
      expect(settings.asInt('version'), 1);
      expect(settings.asString('onepubUrl'), OnePubSettings.defaultOnePubUrl);
      await _expectProtected(file);
    }, environment: environment);
  });

  test('scoped new settings file is protected before and after saving',
      () async {
    await OnePubSettings.withPathTo(file.parent.path, () async {
      expect(file.existsSync(), isTrue);
      await _expectProtected(file);
      final settings = OnePubSettings.use()
        ..onepubUrl = assertSafeOnePubTestUrl('http://127.0.0.1:58080');
      await settings.save();
      await _expectProtected(file);
    });
  });

  test('ordinary existing settings are untouched by install and scoped read',
      () async {
    final url = assertSafeOnePubTestUrl('http://127.0.0.1:58080');
    final original = 'version: 1\nonepubUrl: $url\n'
        'futureField: untouched\n# retain comment\n';
    file
      ..createSync(recursive: true)
      ..writeAsStringSync(original)
      ..setLastModifiedSync(DateTime.utc(2000));
    final before = await _accessPolicy(file);
    final modified = file.lastModifiedSync();

    await withEnvironment(() async {
      await OnePubSettings.install(dev: false);
      await OnePubSettings.withPathTo(file.parent.path, () async {
        expect(OnePubSettings.use().onepubUrl, url);
      });
    }, environment: environment);

    expect(file.readAsStringSync(), original);
    expect(file.lastModifiedSync(), modified);
    expect(await _accessPolicy(file), before);
  });
}
