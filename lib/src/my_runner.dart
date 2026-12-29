/* Copyright (C) OnePub IP Pty Ltd - All Rights Reserved
 * licensed under the GPL v2.
 * Written by Brett Sutton <bsutton@onepub.dev>, Jan 2022
 */

import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:dcli_core/dcli_core.dart';

import 'commands/doctor.dart';
import 'commands/export.dart';
import 'commands/import.dart';
import 'commands/login.dart';
import 'commands/logout.dart';
import 'commands/project.dart';
import 'commands/pub.dart' as onepub;
import 'commands/run.dart';
import 'exceptions.dart';
import 'onepub_settings.dart';

///
///
class MyRunner extends CommandRunner<int> {
  List<String> args;

  late ArgResults results;

  MyRunner(List<String> args, super.executableName, super.description)
      : args = normalizeArgs(args) {
    try {
      onepubCommands();
    } on FormatException catch (e) {
      throw ExitException(exitCode: 1, message: e.message);
    }
  }

  static bool isProjectScopedCommand(Iterable<String> arguments) {
    final command = arguments.where((arg) => !arg.startsWith('-')).firstOrNull;
    return const {'project', 'run'}.contains(command);
  }

  /// Keeps the historical `onepub login` spelling while `login` also owns
  /// explicit authentication-method subcommands.
  static List<String> normalizeArgs(Iterable<String> arguments) {
    final normalized = List<String>.of(arguments);
    // Only normalize the root login command. A child command passed after
    // `run --` may itself be named login.
    final loginIndex = normalized.indexWhere((arg) => !arg.startsWith('-'));
    if (loginIndex == -1 || normalized[loginIndex] != 'login') {
      return normalized;
    }
    if (loginIndex != -1 &&
        normalized.skip(loginIndex + 1).every((arg) => arg == '--choose')) {
      normalized.add('_interactive');
    }
    return normalized;
  }

  Future<void> init() async {
    addColorFlag(argParser);

    results = argParser.parse(args);

    Settings().setVerbose(enabled: results['debug'] as bool);

    final version = results['version'] as bool;
    if (version) {
      // no output required as the startup logic already prints the version.
      exit(0);
    }

    if (!_requiresSettings(results)) {
      return;
    }

    await OnePubSettings.install(dev: results['dev'] as bool);
    OnePubSettings.use().nonStandardUrlWarning();
  }

  bool _requiresSettings(ArgResults results) {
    var current = results;

    if (current.command == null ||
        const {'project', 'run'}.contains(current.command!.name)) {
      // Project context is independent of the legacy global login and settings.
      return false;
    }

    while (true) {
      if (current.options.contains('help') && current.flag('help')) {
        return false;
      }

      final command = current.command;
      if (command == null) {
        return current.name != 'help';
      }
      current = command;
    }
  }

  void onepubCommands() {
    argParser
      ..addFlag('debug',
          negatable: false, abbr: 'd', help: 'Enable verbose logging')
      ..addFlag('version',
          negatable: false, help: 'Displays the onepub version no. and exits.')
      ..addFlag('dev',
          hide: true,
          negatable: false,
          help: 'Allows for configuration of localhost for '
              'use in a development environment.');

    addCommand(DoctorCommand());
    addCommand(OnePubLoginCommand());
    addCommand(OnePubLogoutCommand());
    addCommand(ImportCommand());
    addCommand(ExportCommand());
    addCommand(onepub.PubCommand());
    addCommand(ProjectCommand());
    addCommand(RunCommand());
  }

  // @override
  // String get directory {
  //   if (results.options.contains('directory') &&
  //       results.wasParsed('directory')) {
  //     return results['directory'] as String;
  //   }

  //   /// if we are in a unit test and directory hasn't been passed
  //   if (Scope.hasScopeKey(unitTestWorkingDirectoryKey)) {
  //     return Scope.use(unitTestWorkingDirectoryKey);
  //   }
  //   //  no working dir
  //   return '';
  // }

  bool get verbose {
    if (!results.options.contains('verbose')) {
      return false;
    }
    return results['verbose'] as bool;
  }

  static void addColorFlag(ArgParser argParser) {
    argParser.addFlag(
      'color',
      help: 'Use colors in terminal output.\n'
          'Defaults to color when connected to a '
          'terminal, and no-color otherwise.',
    );
  }
}
