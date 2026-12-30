import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';
import 'package:yaml/yaml.dart';

import '../exceptions.dart';
import '../token_store/credential.dart';
import '../token_store/io.dart';
import '../token_store/token_store.dart';

/// A local link to a server-assigned project. This file contains no credentials
/// and is never an authority for project membership or package approvals.
class ProjectContext {
  static const filename = 'onepub.project.yaml';
  static final _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
  static const _trustedHosts = {
    'onepub.dev',
    'beta.onepub.dev',
    'staging.onepub.dev',
  };

  final Directory root;
  final String projectId;
  final Uri hostedUrl;

  ProjectContext._(this.root, this.projectId, this.hostedUrl);

  /// Only the nearest package is considered. In particular, a nested Dart
  /// package cannot inherit an outer project's repository by accident.
  static Directory packageRoot(Directory startingDirectory) {
    var directory = Directory(startingDirectory.resolveSymbolicLinksSync());
    while (true) {
      final pubspec = p.join(directory.path, 'pubspec.yaml');
      if (FileSystemEntity.typeSync(pubspec, followLinks: false) ==
          FileSystemEntityType.file) {
        return directory;
      }
      if (FileSystemEntity.typeSync(pubspec, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw _failure('The nearest pubspec.yaml is not a regular file.');
      }
      final parent = directory.parent;
      if (parent.path == directory.path) {
        throw _failure('Run this command inside a Dart or Flutter package.');
      }
      directory = parent;
    }
  }

  /// The hosted prefix is supplied explicitly by OnePub. Do not manufacture
  /// a new server route from an organisation name or a local directory.
  static Uri checkHostedUrl(String value, String projectId,
      {required bool dev}) {
    if (!_idPattern.hasMatch(projectId)) {
      throw _failure('Invalid server-assigned project ID.');
    }
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !uri.hasAuthority ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        value.contains('%') ||
        value.contains(r'\')) {
      throw _failure('Invalid project hosted URL. Use the URL from OnePub.');
    }
    final trusted = uri.scheme == 'https' &&
        _trustedHosts.contains(uri.host) &&
        !uri.hasPort;
    final local = dev &&
        uri.scheme == 'http' &&
        uri.host == '127.0.0.1' &&
        uri.hasPort &&
        uri.port > 1024;
    if (!trusted && !local) {
      throw _failure('Project hosted URLs must use a trusted OnePub HTTPS '
          'host. Local loopback fixtures require --dev.');
    }
    final authority = '${uri.scheme}://${uri.authority}';
    final path = uri.path.endsWith('/') ? uri.path : '${uri.path}/';
    final segments = path.split('/');
    if (segments.length < 4 ||
        segments.first.isNotEmpty ||
        segments.last.isNotEmpty ||
        !segments
            .skip(1)
            .take(segments.length - 2)
            .every(_idPattern.hasMatch) ||
        segments[segments.length - 2] != projectId ||
        (value != '$authority$path' &&
            value != '$authority${path.substring(0, path.length - 1)}')) {
      throw _failure('Use a canonical project-specific hosted URL ending in '
          'the exact project ID.');
    }
    return Uri.parse('$authority$path');
  }

  factory ProjectContext.link(Directory startingDirectory,
      {required String projectId,
      required String hostedUrl,
      required bool dev}) {
    final root = packageRoot(startingDirectory);
    final context = ProjectContext._(
        root, projectId, checkHostedUrl(hostedUrl, projectId, dev: dev));
    final file = File(p.join(root.path, filename));
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type != FileSystemEntityType.notFound) {
      final previous = ProjectContext.load(startingDirectory, dev: dev);
      if (previous.projectId != context.projectId ||
          previous.hostedUrl != context.hostedUrl) {
        throw _failure('This package already links to a different project. '
            'Review its project and IDE settings before replacing the link.');
      }
      return previous;
    }
    // The config is non-secret and intentionally suitable for source control.
    // Exclusive creation prevents replacing a concurrently created link.
    file
      ..createSync(exclusive: true)
      ..writeAsStringSync(
        // Both values have a restricted alphabet. Quote IDs such as
        // "true" and "001" to preserve their exact string representation.
        'version: 1\n'
        "projectId: '${context.projectId}'\n"
        "hostedUrl: '${context.hostedUrl}'\n",
        flush: true,
      );
    return context;
  }

  factory ProjectContext.load(Directory startingDirectory,
      {required bool dev}) {
    final root = packageRoot(startingDirectory);
    final file = File(p.join(root.path, filename));
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw _failure('No project link in the nearest package. '
          'Run onepub project link first.');
    }
    Object? contents;
    try {
      if (file.lengthSync() > 4096) {
        throw const FormatException();
      }
      contents = loadYaml(file.readAsStringSync());
    } on YamlException {
      throw _failure('Invalid $filename.');
    } on FormatException {
      // Do not echo file contents in diagnostics.
      throw _failure('Invalid $filename.');
    }
    if (contents is! YamlMap ||
        contents.length != 3 ||
        contents['version'] is! int ||
        contents['version'] != 1 ||
        contents['projectId'] is! String ||
        contents['hostedUrl'] is! String) {
      throw _failure('Invalid $filename.');
    }
    final projectId = contents['projectId'] as String;
    return ProjectContext._(
      root,
      projectId,
      checkHostedUrl(contents['hostedUrl'] as String, projectId, dev: dev),
    );
  }

  /// Never use a broad or overlapping credential as a project credential.
  /// Some Dart versions use prefix matching for repository auth. Refuse an
  /// ambiguous configuration rather than risk using another credential.
  Future<Credential?> exactCredential({TokenStore? store}) async {
    if (store == null && dartConfigDir == null) {
      throw _failure('Unable to locate Dart’s credential store.');
    }
    final credentials = await (store ?? TokenStore(dartConfigDir)).credentials;
    Credential? exact;
    for (final credential in credentials) {
      if (credential.url == hostedUrl) {
        if (exact != null) {
          throw _failure('Multiple credentials exist for this project URL.');
        }
        exact = credential;
      } else if (credential.canAuthenticate(hostedUrl.toString()) ||
          _contains(hostedUrl, credential.url)) {
        throw _failure('An overlapping Dart credential exists. Remove that '
            'credential or use a separate Dart credential store.');
      }
    }
    return exact;
  }

  static bool _contains(Uri parent, Uri child) {
    final a = parent.toString().toLowerCase();
    final b = child.toString().toLowerCase();
    return (b.endsWith('/') ? b : '$b/').startsWith(a);
  }

  Future<void> requireCredential({TokenStore? store}) async {
    final credential = await exactCredential(store: store);
    final env = credential?.env;
    if (credential == null ||
        !credential.isValid() ||
        (env != null
            ? (Platform.environment[env] ?? '').isEmpty
            : (credential.token ?? '').isEmpty)) {
      throw _failure('No usable project credential for the exact hosted URL. '
          'Run onepub project token --hosted-url <url> first.');
    }
  }

  static ExitException _failure(String message) =>
      ExitException(exitCode: 1, message: message);
}

/// Replace a local IDE settings file atomically, without ever placing its
/// existing contents in command output. Refuse concurrent editor changes.
void replaceProjectSettings(File destination, String previous, String updated,
    {required bool existed}) {
  if (previous == updated) {
    return;
  }
  final temporary = File('${destination.path}.${const Uuid().v4()}.tmp');
  try {
    temporary.createSync(exclusive: true);
    if (!Platform.isWindows) {
      // Settings may contain pre-existing private fields, even though OnePub
      // never writes them. Keep replacement bytes user-private.
      final result = Process.runSync('chmod', ['600', temporary.path]);
      if (result.exitCode != 0) {
        throw ProjectContext._failure('Cannot protect IDE settings file.');
      }
    }
    temporary.writeAsStringSync(updated, flush: true);
    final type =
        FileSystemEntity.typeSync(destination.path, followLinks: false);
    if (existed
        ? type != FileSystemEntityType.file ||
            destination.readAsStringSync() != previous
        : type != FileSystemEntityType.notFound) {
      throw ProjectContext._failure(
          'IDE settings changed while editing. Retry.');
    }
    temporary.renameSync(destination.path);
  } finally {
    if (temporary.existsSync()) {
      temporary.deleteSync();
    }
  }
}
