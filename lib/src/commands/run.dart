import 'dart:io';

import 'package:args/command_runner.dart';

import '../exceptions.dart';
import '../project/project_capability.dart';
import '../project/project_context.dart';
import 'project.dart';

class RunCommand extends Command<int> {
  @override
  String get name => 'run';

  @override
  String get invocation => 'onepub run -- <command> [arguments]';

  @override
  String get description => 'Run a command using the linked project’s hosted '
      'repository without changing the machine-wide environment.';

  @override
  Future<int> run() async {
    final arguments = argResults!.rest;
    if (arguments.isEmpty || arguments.first.trim().isEmpty) {
      throw ExitException(exitCode: 1, message: invocation);
    }
    if (arguments.contains('--offline')) {
      throw ExitException(
          exitCode: 1,
          message: 'Offline resolution cannot check current curated policy.');
    }
    final project = ProjectContext.load(Directory.current,
        dev: globalResults?.flag('dev') ?? false);
    await project.requireCredential();
    await requireProjectCapability(project.hostedUrl);
    await runProjectProcess(arguments.first, arguments.skip(1).toList(),
        environment: {'PUB_HOSTED_URL': project.hostedUrl.toString()});
    return 0;
  }
}
