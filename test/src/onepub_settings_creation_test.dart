import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:dcli_core/dcli_core.dart';
import 'package:onepub/src/onepub_settings.dart';
import 'package:path/path.dart' as p;
import 'package:settings_yaml/settings_yaml.dart';
import 'package:test/test.dart';

import '../test_settings.dart';

/// Check the actual file's native access policy, not only whether save returns.
Object _accessPolicy(File file) {
  if (!Platform.isWindows) {
    return file.statSync().mode & 0x1ff;
  }
  return _windowsAccessPolicy(file);
}

typedef _WindowsPolicy = ({
  String sddl,
  int control,
  String? accessSacl,
});

/// Independent read-only fixture using the Windows named security query.
/// No PowerShell modules, locale-dependent command output or duplicate
/// implementation of the production secure-save logic.
_WindowsPolicy _windowsAccessPolicy(File file) {
  final kernel = DynamicLibrary.open('kernel32.dll');
  final security = DynamicLibrary.open('advapi32.dll');
  final alloc = kernel.lookupFunction<Pointer<Void> Function(Uint32, IntPtr),
      Pointer<Void> Function(int, int)>('LocalAlloc');
  final free = kernel.lookupFunction<Pointer<Void> Function(Pointer<Void>),
      Pointer<Void> Function(Pointer<Void>)>('LocalFree');
  final read = security.lookupFunction<
      Uint32 Function(
          Pointer<Uint16>,
          Uint32,
          Uint32,
          Pointer<Pointer<Void>>,
          Pointer<Pointer<Void>>,
          Pointer<Pointer<Void>>,
          Pointer<Pointer<Void>>,
          Pointer<Pointer<Void>>),
      int Function(
          Pointer<Uint16>,
          int,
          int,
          Pointer<Pointer<Void>>,
          Pointer<Pointer<Void>>,
          Pointer<Pointer<Void>>,
          Pointer<Pointer<Void>>,
          Pointer<Pointer<Void>>)>('GetNamedSecurityInfoW');
  final stringify =
      security.lookupFunction<
              Int32 Function(Pointer<Void>, Uint32, Uint32,
                  Pointer<Pointer<Uint16>>, Pointer<Uint32>),
              int Function(Pointer<Void>, int, int, Pointer<Pointer<Uint16>>,
                  Pointer<Uint32>)>(
          'ConvertSecurityDescriptorToStringSecurityDescriptorW');
  final getControl = security.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint16>, Pointer<Uint32>),
      int Function(Pointer<Void>, Pointer<Uint16>,
          Pointer<Uint32>)>('GetSecurityDescriptorControl');
  final getSacl = security.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Int32>, Pointer<Pointer<Void>>,
          Pointer<Int32>),
      int Function(Pointer<Void>, Pointer<Int32>, Pointer<Pointer<Void>>,
          Pointer<Int32>)>('GetSecurityDescriptorSacl');
  final owned = <Pointer<Void>>[];
  Pointer<T> allocate<T extends NativeType>(int size) {
    final pointer = alloc(0x40, size); // LMEM_FIXED | LMEM_ZEROINIT
    expect(pointer, isNot(nullptr), reason: 'LocalAlloc');
    owned.add(pointer);
    return pointer.cast<T>();
  }

  try {
    final path = file.path.codeUnits;
    final nativePath = allocate<Uint16>((path.length + 1) * sizeOf<Uint16>());
    nativePath.asTypedList(path.length).setAll(0, path);
    final descriptor = allocate<Pointer<Void>>(sizeOf<Pointer<Void>>());
    // Owner/group/DACL plus the access-related SACL classes (not auditing).
    final status = read(
        nativePath, 1, 0x1f7, nullptr, nullptr, nullptr, nullptr, descriptor);
    expect(status, 0, reason: 'GetNamedSecurityInfoW');
    owned.add(descriptor.value);
    final control = allocate<Uint16>(sizeOf<Uint16>());
    final revision = allocate<Uint32>(sizeOf<Uint32>());
    expect(getControl(descriptor.value, control, revision), isNot(0));

    final text = allocate<Pointer<Uint16>>(sizeOf<Pointer<Uint16>>());
    final length = allocate<Uint32>(sizeOf<Uint32>());
    expect(stringify(descriptor.value, 1, 7, text, length), isNot(0));
    owned.add(text.value.cast<Void>());
    final characters = text.value.asTypedList(length.value);
    final sddl = String.fromCharCodes(
        characters.takeWhile((character) => character != 0));

    final present = allocate<Int32>(sizeOf<Int32>());
    final defaulted = allocate<Int32>(sizeOf<Int32>());
    final sacl = allocate<Pointer<Void>>(sizeOf<Pointer<Void>>());
    expect(getSacl(descriptor.value, present, sacl, defaulted), isNot(0));
    final accessSacl = sacl.value == nullptr
        ? null
        : base64Encode(
            sacl.value.cast<Uint8>().asTypedList(sacl.value.cast<Uint16>()[1]));
    return (sddl: sddl, control: control.value, accessSacl: accessSacl);
  } finally {
    for (final pointer in owned.reversed) {
      free(pointer);
    }
  }
}

void _expectProtected(File file) {
  final policy = _accessPolicy(file);
  if (Platform.isWindows) {
    // SettingsYaml uses an exclusive protected owner-rights grant. Windows
    // may normalize the AUTO_INHERITED bit during replacement but must not
    // introduce any other ACE or remove the protection flag.
    final windows = policy as _WindowsPolicy;
    expect(windows.sddl, matches(RegExp(r'D:P(?:AI)?\(A;;FA;;;OW\)$')));
    expect(windows.control & 0x1000, 0x1000);
    expect(windows.accessSacl, isNull);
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
      _expectProtected(file);
    }, environment: environment);
  });

  test('scoped new settings file is protected before and after saving',
      () async {
    await OnePubSettings.withPathTo(file.parent.path, () async {
      expect(file.existsSync(), isTrue);
      _expectProtected(file);
      final settings = OnePubSettings.use()
        ..onepubUrl = assertSafeOnePubTestUrl('http://127.0.0.1:58080');
      await settings.save();
      _expectProtected(file);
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
    final before = _accessPolicy(file);
    final modified = file.lastModifiedSync();

    await withEnvironment(() async {
      await OnePubSettings.install(dev: false);
      await OnePubSettings.withPathTo(file.parent.path, () async {
        expect(OnePubSettings.use().onepubUrl, url);
      });
    }, environment: environment);

    expect(file.readAsStringSync(), original);
    expect(file.lastModifiedSync(), modified);
    expect(_accessPolicy(file), before);
  });
}
