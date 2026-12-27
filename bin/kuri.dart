import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:kuri/actions.dart';
import 'package:kuri/app.dart';
import 'package:kuri/common.dart';
import 'package:kuri/releases.dart';
import 'package:kuri/tui.dart';

const version = String.fromEnvironment('APP_VERSION', defaultValue: 'dev');

const usage = '''
kuri: install, update, roll back and cleanly remove AppImages

  kuri                                 Open the app browser
  kuri add <file | URL | owner/repo>   Install an AppImage
      --name <name>                    Choose its id and command name
      --asset <pattern>                Choose a GitHub file, e.g. "*-full.AppImage"
  kuri adopt [folder...]               Import AppImages you already have
  kuri list [--json]                   Show installed apps
  kuri info <app> [--json]             Show details about an app
  kuri update [app...] [--check]       Update apps, or only check for updates
  kuri source <app> <owner/repo | URL> Choose where an app gets its updates
      --asset <pattern>                Choose a GitHub file
  kuri rollback <app>                  Return to the previous version and pin it
  kuri pin <app>                       Stop updating an app
  kuri unpin <app>                     Allow updates again
  kuri remove <app> [--purge]          Remove an app; --purge also offers its data
  kuri doctor [--fix]                  Find problems and repair integration
  kuri self-update [--check]           Update Kuri itself

  kuri --version | --help''';

ArgParser buildParser() {
  final parser = ArgParser()
    ..addFlag('help', abbr: 'h', negatable: false)
    ..addFlag('version', negatable: false);
  parser.addCommand('add')
    ..addOption('name')
    ..addOption('asset');
  parser.addCommand('adopt');
  parser.addCommand('list').addFlag('json', negatable: false);
  parser.addCommand('info').addFlag('json', negatable: false);
  parser.addCommand('update').addFlag('check', negatable: false);
  parser.addCommand('self-update').addFlag('check', negatable: false);
  parser.addCommand('source').addOption('asset');
  parser.addCommand('rollback');
  parser.addCommand('pin');
  parser.addCommand('unpin');
  parser.addCommand('remove').addFlag('purge', negatable: false);
  parser.addCommand('doctor').addFlag('fix', negatable: false);
  return parser;
}

Future<void> main(List<String> arguments) async {
  try {
    exitCode = await run(buildParser().parse(arguments));
  } on FormatException catch (e) {
    stderr.writeln('kuri: ${e.message}\nRun kuri --help for usage');
    exitCode = 2;
  } on KuriException catch (e) {
    stderr.writeln('kuri: $e');
    exitCode = 1;
  } on IOException catch (e) {
    stderr.writeln('kuri: $e');
    exitCode = 1;
  } finally {
    closeClient();
  }
}

Future<int> run(ArgResults args) async {
  if (args.flag('version')) {
    print('kuri $version');
    return 0;
  }
  final command = args.command;
  if (args.flag('help') || command == null) {
    if (args.rest.isNotEmpty) {
      throw FormatException('unknown command "${args.rest.first}"');
    }
    if (args.flag('help') ||
        !Platform.isLinux ||
        !stdin.hasTerminal ||
        !stdout.hasTerminal) {
      print(usage);
    } else {
      await runTui(version);
    }
    return 0;
  }
  if (!Platform.isLinux) throw KuriException('kuri only runs on Linux');

  String target() => command.rest.length == 1
      ? command.rest.single
      : throw FormatException('${command.name} needs exactly one argument');

  switch (command.name) {
    case 'add':
      await add(
        target(),
        name: command.option('name'),
        asset: command.option('asset'),
      );
    case 'adopt':
      await adopt(command.rest);
    case 'list':
      printList(App.all(), json: command.flag('json'));
    case 'info':
      printInfo(App.find(target()), json: command.flag('json'));
    case 'update':
      return updateAll(command.rest, checkOnly: command.flag('check'));
    case 'self-update':
      await selfUpdate(version, checkOnly: command.flag('check'));
    case 'source':
      final [id, source] = command.rest.length == 2
          ? command.rest
          : throw FormatException(
              'source needs an app and a GitHub project or URL',
            );
      await setSource(App.find(id), source, asset: command.option('asset'));
    case 'rollback':
      await rollback(App.find(target()));
    case 'pin' || 'unpin':
      final app = App.find(target())..pinned = command.name == 'pin';
      app.save();
      print('${app.id}: ${command.name}ned at ${app.current.version}');
    case 'remove':
      await remove(App.find(target()), purge: command.flag('purge'));
    case 'doctor':
      return await doctor(fix: command.flag('fix')) == 0 ? 0 : 1;
  }
  return 0;
}

Future<int> updateAll(List<String> ids, {required bool checkOnly}) async {
  final apps = ids.isEmpty ? App.all() : ids.map(App.find).toList();
  final checks = apps.map(checkForUpdate).toList(); // All run at once.
  var failed = false;
  for (final (index, app) in apps.indexed) {
    final check = await checks[index];
    if (check.failed) {
      stderr.writeln('${app.id}: ${check.message}');
      failed = true;
      continue;
    }
    print('${app.id}: ${check.message}');
    final release = check.release;
    if (release == null || checkOnly) continue;
    try {
      await installUpdate(app, release);
    } on Exception catch (e) {
      stderr.writeln('${app.id}: $e');
      failed = true;
    }
  }
  return failed ? 1 : 0;
}

void printList(List<App> apps, {required bool json}) {
  if (json) return print(jsonEncode(apps));
  if (apps.isEmpty) return print('No apps installed');
  final width = apps
      .map((app) => app.id.length)
      .reduce((a, b) => a > b ? a : b);
  for (final app in apps) {
    final pinned = app.pinned ? '  (pinned)' : '';
    print('${app.id.padRight(width)}  ${app.current.version}$pinned');
  }
}

void printInfo(App app, {required bool json}) {
  if (json) return print(jsonEncode(app));
  print('''
Name:      ${app.name}
Version:   ${app.current.version}${app.pinned ? ' (pinned)' : ''}
Previous:  ${app.previous?.version ?? 'none'}
Source:    ${app.updateInfo ?? 'none'}
Size:      ${formatSize(app.size)}
Updated:   ${app.updatedAt.toString().split('.').first}
File:      ${app.file.path}''');
}
