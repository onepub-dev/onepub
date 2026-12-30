import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dcli_core/dcli_core.dart' as core;
import 'package:path/path.dart' as p;

import '../exceptions.dart';
import '../project/project_capability.dart';
import '../project/project_context.dart';
import '../project/vscode_settings.dart';

class ProjectCommand extends Command<int> {
  ProjectCommand() {
    addSubcommand(ProjectLinkCommand());
    addSubcommand(ProjectStatusCommand());
    addSubcommand(ProjectTokenCommand());
    addSubcommand(ProjectVsCodeCommand());
  }

  @override
  String get name => 'project';

  @override
  String get description => 'Manage a linked curated package project.';
}

abstract class _ProjectSubcommand extends Command<int> {
  bool get dev => globalResults?.flag('dev') ?? false;

  ProjectContext context() => ProjectContext.load(Directory.current, dev: dev);

  void noArguments() {
    if (argResults!.rest.isNotEmpty) {
      throw ExitException(exitCode: 1, message: 'Unexpected arguments.');
    }
  }
}

class ProjectLinkCommand extends _ProjectSubcommand {
  ProjectLinkCommand() {
    argParser.addOption('hosted-url',
        valueHelp: 'url', help: 'Exact project hosted URL supplied by OnePub.');
  }

  @override
  String get name => 'link';

  @override
  String get invocation =>
      'onepub project link <project-id> --hosted-url <url>';

  @override
  String get description =>
      'Link the nearest Dart/Flutter package to a project. '
      'This only creates a non-secret local configuration file.';

  @override
  Future<int> run() async {
    final arguments = argResults!.rest;
    final url = argResults!.option('hosted-url');
    if (arguments.length != 1 || url == null) {
      throw ExitException(exitCode: 1, message: invocation);
    }
    final hosted =
        ProjectContext.checkHostedUrl(url, arguments.single, dev: dev);
    await requireProjectCapability(hosted);
    final project = ProjectContext.link(Directory.current,
        projectId: arguments.single, hostedUrl: url, dev: dev);
    print('Linked project ${project.projectId} (${project.hostedUrl}).');
    print('Install the project credential: onepub project token '
        '--hosted-url ${project.hostedUrl}');
    return 0;
  }
}

class ProjectStatusCommand extends _ProjectSubcommand {
  @override
  String get name => 'status';

  @override
  String get description => 'Show the local project link (no network access).';

  @override
  Future<int> run() async {
    noArguments();
    final project = context();
    final credential = await project.exactCredential();
    print('Project: ${project.projectId}');
    print('Hosted URL: ${project.hostedUrl}');
    print(
        'Exact Dart credential: ${credential != null ? 'present' : 'missing'}');
    return 0;
  }
}

class ProjectTokenCommand extends _ProjectSubcommand {
  ProjectTokenCommand() {
    argParser
      ..addOption('hosted-url',
          valueHelp: 'url',
          help: 'Confirm the exact project URL issued by OnePub.')
      ..addOption('env-var',
          valueHelp: 'name',
          help: 'Use an already supplied project token environment variable '
              'instead of the interactive Dart token prompt.')
      ..addFlag('fvm',
          negatable: false, help: 'Use fvm dart for the Dart token command.');
  }

  @override
  String get name => 'token';

  @override
  String get description => 'Install a separately issued project credential '
      'using Dart’s URL-bound token store. Does not request a token.';

  @override
  Future<int> run() async {
    noArguments();
    final project = context();
    final url = argResults!.option('hosted-url');
    if (url == null ||
        ProjectContext.checkHostedUrl(url, project.projectId, dev: dev) !=
            project.hostedUrl) {
      throw ExitException(
          exitCode: 1,
          message: 'Confirm the linked URL using '
              '--hosted-url <url> from OnePub.');
    }
    final env = argResults!.option('env-var');
    if (env != null &&
        (!RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$').hasMatch(env) ||
            (Platform.environment[env] ?? '').isEmpty)) {
      throw ExitException(
          exitCode: 1,
          message: 'Supply a nonempty project token environment variable.');
    }
    await requireProjectCapability(project.hostedUrl);
    await project.exactCredential(); // refuses overlapping token prefixes
    final viaFvm = argResults!.flag('fvm');
    final command = viaFvm ? 'fvm' : 'dart';
    final arguments = [
      if (viaFvm) 'dart',
      'pub',
      'token',
      'add',
      project.hostedUrl.toString(),
      if (env != null) ...['--env-var', env],
    ];
    // Dart manages the token, including interactive input. A token value is
    // never a OnePub command line argument or a workspace setting.
    await runProjectProcess(command, arguments);
    await project.requireCredential();
    return 0;
  }
}

class ProjectVsCodeCommand extends _ProjectSubcommand {
  @override
  String get name => 'vscode';

  @override
  String get description => 'Configure the linked folder’s VS Code Dart '
      'environment. Open it alone in a dedicated VS Code window.';

  @override
  Future<int> run() async {
    noArguments();
    final project = context();
    await project.requireCredential();
    await requireProjectCapability(project.hostedUrl);
    configureVsCode(project);
    print('Configured dart.env.PUB_HOSTED_URL in .vscode/settings.json.');
    print('Open this package as a single folder and reload VS Code. '
        'Multi-root workspaces and embedded terminals need separate setup.');
    return 0;
  }
}

/// Windows may launch batch files through cmd.exe even when Dart does not
/// request a shell. Permit only unambiguous simple arguments for those wrappers
/// (including the standard Flutter launcher). Native executables are
/// unaffected.
void validateWindowsBatchInvocation(String executable, List<String> arguments) {
  if (RegExp(r'[&|<>^()%!"\r\n]').hasMatch(executable) ||
      arguments.any((argument) =>
          !RegExp(r'^[A-Za-z0-9_.,:/\\=+@~-]+$').hasMatch(argument))) {
    throw ExitException(
        exitCode: 1,
        message: 'Windows batch launcher arguments '
            'need shell handling. Use a native executable instead.');
  }
}

String _windowsExecutable(String executable, List<String> arguments) {
  final explicit = p.isAbsolute(executable) ||
      executable.contains(r'\') ||
      executable.contains('/');
  String? resolved;
  if (explicit) {
    final file = File(executable).absolute;
    if (file.existsSync()) {
      resolved = file.path;
    } else if (p.extension(file.path).isEmpty) {
      for (final extension in ['.exe', '.com', '.bat', '.cmd']) {
        final candidate = '${file.path}$extension';
        if (File(candidate).existsSync()) {
          resolved = candidate;
          break;
        }
      }
    }
  } else {
    resolved = core.which(executable).path;
  }
  if (resolved == null || !File(resolved).existsSync()) {
    throw ExitException(
        exitCode: 1,
        message: 'Unable to locate the Windows executable or batch launcher.');
  }
  final extension = p.extension(resolved).toLowerCase();
  if (extension == '.bat' || extension == '.cmd') {
    validateWindowsBatchInvocation(resolved, arguments);
  } else if (!const {'.exe', '.com'}.contains(extension)) {
    throw ExitException(
        exitCode: 1,
        message:
            'Use a Windows executable or supported simple batch launcher.');
  }
  return File(resolved).absolute.path;
}

/// Preserve child arguments, working directory and inherited terminal streams.
/// Do not explicitly invoke a shell; Windows batch launchers have separate
/// restrictions because the OS may launch them via its own shell.
Future<void> runProjectProcess(String executable, List<String> arguments,
    {Map<String, String>? environment}) async {
  late final Process process;
  try {
    final resolved = Platform.isWindows
        ? _windowsExecutable(executable, arguments)
        : executable;
    process = await Process.start(resolved, arguments,
        environment: environment, mode: ProcessStartMode.inheritStdio);
  } on ProcessException {
    // ProcessException includes all arguments and may reveal a user's secrets.
    throw ExitException(
        exitCode: 1,
        message: 'Unable to start the command. '
            'Check that the executable is installed and on PATH.');
  }
  final code = await process.exitCode;
  if (code != 0) {
    throw ExitException(
        exitCode: code < 0 ? 128 - code : code,
        message: 'The command did not complete successfully.');
  }
}
