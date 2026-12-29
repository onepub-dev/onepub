import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../exceptions.dart';
import 'project_context.dart';

/// Update only the folder's dart.env.PUB_HOSTED_URL setting. VS Code accepts
/// JSON with comments and trailing commas; a surgical edit preserves those
/// comments, formatting, FVM paths and all other settings.
void configureVsCode(ProjectContext project) {
  final directory = Directory(p.join(project.root.path, '.vscode'));
  final directoryType =
      FileSystemEntity.typeSync(directory.path, followLinks: false);
  if (directoryType == FileSystemEntityType.notFound) {
    directory.createSync();
  } else if (directoryType != FileSystemEntityType.directory) {
    throw _invalid('The .vscode directory is not a regular directory.');
  }
  final file = File(p.join(directory.path, 'settings.json'));
  final type = FileSystemEntity.typeSync(file.path, followLinks: false);
  if (type != FileSystemEntityType.file &&
      type != FileSystemEntityType.notFound) {
    throw _invalid('The VS Code settings file is not a regular file.');
  }
  final existed = type == FileSystemEntityType.file;
  if (existed && file.lengthSync() > (1 << 20)) {
    throw _invalid('The VS Code settings file is too large.');
  }
  final previous = existed ? file.readAsStringSync() : '{}\n';
  final updated = mergeVsCodeSettings(previous, project.hostedUrl.toString());
  replaceProjectSettings(file, previous, updated, existed: existed);
}

String mergeVsCodeSettings(String source, String hostedUrl) {
  final root = _JsoncParser(source).parse();
  final settings = root.properties;
  if (settings == null) {
    throw _invalid('VS Code settings must be a JSON object.');
  }
  final env = settings['dart.env'];
  if (env == null) {
    return _insert(source, root, 'dart.env',
        '{"PUB_HOSTED_URL": ${jsonEncode(hostedUrl)}}');
  }
  final variables = env.properties;
  if (variables == null) {
    throw _invalid('Existing dart.env is not an object.');
  }
  // On Windows environment variable names are case-insensitive, while JSON
  // property names are not. Reject conflicting spellings on every platform.
  final aliases = variables.keys.where((key) =>
      key.toUpperCase() == 'PUB_HOSTED_URL' && key != 'PUB_HOSTED_URL');
  if (aliases.isNotEmpty) {
    throw _invalid('An ambiguous PUB_HOSTED_URL setting already exists.');
  }
  final existing = variables['PUB_HOSTED_URL'];
  if (existing == null) {
    return _insert(source, env, 'PUB_HOSTED_URL', jsonEncode(hostedUrl));
  }
  if (existing.scalar != hostedUrl) {
    throw _invalid('Existing dart.env.PUB_HOSTED_URL differs from the linked '
        'project. Review it manually before retrying.');
  }
  return source;
}

String _insert(String source, _Node object, String name, String value) {
  // Insert immediately after the brace, leaving all existing content byte-for-
  // byte intact. A separating comma is necessary only for a nonempty object.
  final lineEnding = source.contains('\r\n') ? '\r\n' : '\n';
  final lineStart = source.lastIndexOf('\n', object.start) + 1;
  final prefix = source.substring(lineStart, object.start);
  final indent = '${RegExp(r"^[ \t]*").stringMatch(prefix) ?? ''}  ';
  final content = '$lineEnding$indent${jsonEncode(name)}: $value'
      '${object.properties!.isEmpty ? '' : ','}$lineEnding';
  return source.replaceRange(object.start + 1, object.start + 1, content);
}

ExitException _invalid(String message) =>
    ExitException(exitCode: 1, message: message);

class _Node {
  final int start;
  final Map<String, _Node>? properties;
  final Object? scalar;

  _Node(this.start, {this.properties, this.scalar});
}

/// A bounded JSONC reader for structural locations only. JSON string and scalar
/// validation is delegated to dart:convert. Duplicate properties are refused;
/// malformed input is never rewritten and never included in an error message.
class _JsoncParser {
  final String source;
  var position = 0;

  _JsoncParser(this.source);

  _Node parse() {
    final root = _value(0);
    _space();
    if (position != source.length) {
      _error();
    }
    return root;
  }

  Never _error() =>
      throw _invalid('Invalid or ambiguous VS Code JSON settings.');

  String _peek() => position < source.length ? source[position] : '';

  void _space() {
    while (position < source.length) {
      final char = _peek();
      if (' \t\r\n'.contains(char)) {
        position++;
      } else if (source.startsWith('//', position)) {
        position += 2;
        while (position < source.length && _peek() != '\n' && _peek() != '\r') {
          position++;
        }
      } else if (source.startsWith('/*', position)) {
        final end = source.indexOf('*/', position + 2);
        if (end == -1) {
          _error();
        }
        position = end + 2;
      } else {
        return;
      }
    }
  }

  String _string() {
    final start = position;
    if (_peek() != '"') {
      _error();
    }
    position++;
    while (position < source.length) {
      final char = source[position++];
      if (char == r'\') {
        position++;
      } else if (char == '"') {
        try {
          return jsonDecode(source.substring(start, position)) as String;
        } on FormatException {
          _error();
        }
      }
    }
    _error();
  }

  _Node _value(int depth) {
    if (depth > 128) {
      _error();
    }
    _space();
    final start = position;
    if (_peek() == '{') {
      position++;
      final properties = <String, _Node>{};
      _space();
      while (_peek() != '}') {
        final key = _string();
        if (properties.containsKey(key)) {
          _error();
        }
        _space();
        if (_peek() != ':') {
          _error();
        }
        position++;
        properties[key] = _value(depth + 1);
        _space();
        if (_peek() == '}') {
          break;
        }
        if (_peek() != ',') {
          _error();
        }
        position++;
        _space();
      }
      position++;
      return _Node(start, properties: properties);
    }
    if (_peek() == '[') {
      position++;
      _space();
      while (_peek() != ']') {
        _value(depth + 1);
        _space();
        if (_peek() == ']') {
          break;
        }
        if (_peek() != ',') {
          _error();
        }
        position++;
        _space();
      }
      position++;
      return _Node(start);
    }
    if (_peek() == '"') {
      return _Node(start, scalar: _string());
    }
    while (position < source.length && !' \t\r\n,]} /'.contains(_peek())) {
      position++;
    }
    if (start == position) {
      _error();
    }
    try {
      return _Node(start,
          scalar: jsonDecode(source.substring(start, position)));
    } on FormatException {
      _error();
    }
  }
}
