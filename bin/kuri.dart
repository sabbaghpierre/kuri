import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:args/args.dart';
import 'package:kuri/actions.dart';
import 'package:kuri/app.dart';
import 'package:kuri/changelog.dart';
import 'package:kuri/common.dart';
import 'package:kuri/completion.dart';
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
  kuri changelog <app>                 Show what's new in an app
  kuri update [app...] [--check]       Update apps, or only check for updates
  kuri source <app> <owner/repo | URL> Choose where an app gets its updates
      --asset <pattern>                Choose a GitHub file
  kuri rollback <app>                  Return to the previous version
  kuri pin <app>                       Stop updating an app
  kuri unpin <app>                     Allow updates again
  kuri remove <app> [--purge] [--yes]  Remove an app; --purge also offers its data
                                       and --yes removes the app without asking
  kuri doctor [--fix]                  Find problems and repair integration
  kuri self-update [--check]           Update Kuri itself
  kuri completion <bash | zsh | fish>  Print a script for tab completion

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
  parser.addCommand('changelog');
  parser.addCommand('update').addFlag('check', negatable: false);
  parser.addCommand('self-update').addFlag('check', negatable: false);
  parser.addCommand('source').addOption('asset');
  parser.addCommand('rollback');
  parser.addCommand('pin');
  parser.addCommand('unpin');
  parser.addCommand('remove')
    ..addFlag('purge', negatable: false)
    ..addFlag('yes', abbr: 'y', negatable: false);
  parser.addCommand('doctor').addFlag('fix', negatable: false);
  parser.addCommand('completion');
  return parser;
}

Future<void> main(List<String> arguments) async {
  try {
    exitCode = await runZoned(
      () => run(buildParser().parse(arguments)),
      zoneSpecification: ZoneSpecification(
        print: (_, parent, zone, text) {
          showStatus(null);
          parent.print(zone, text);
        },
      ),
    );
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
    case 'changelog':
      await printChangelog(App.find(target()));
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
      final app = App.find(target());
      if (!command.flag('yes')) {
        if (!stdin.hasTerminal) {
          throw KuriException('pass --yes to remove an app from a script');
        }
        if (!await confirm('Remove ${app.name}?')) return 1;
      }
      await remove(app, purge: command.flag('purge'));
    case 'doctor':
      final (:problems, :repairable) = await doctor(fix: command.flag('fix'));
      if (repairable > 0) print('Run kuri doctor --fix to repair $repairable');
      return problems == 0 ? 0 : 1;
    case 'completion':
      final shell = target();
      // The scripts call this to complete app ids.
      if (shell == 'apps') {
        App.all().map((app) => app.id).forEach(print);
      } else {
        print(completionScript(shell, buildParser()));
      }
  }
  return 0;
}

Future<int> updateAll(List<String> ids, {required bool checkOnly}) async {
  final apps = ids.isEmpty ? App.all() : ids.map(App.find).toList();
  if (apps.isEmpty) {
    print('No apps installed');
    return 0;
  }
  showStatus('Checking for updates…');
  final checks = await Future.wait(
    apps.map((app) => checkForUpdate(app, reuse: !checkOnly)),
  );
  showStatus(null);

  // Without names, apps that need no attention are only counted.
  final rows = [
    for (final (index, app) in apps.indexed)
      if (ids.isNotEmpty ||
          checks[index].status == .available ||
          checks[index].status == .failed)
        (app, checks[index]),
  ]..sort((a, b) => a.$2.status.index.compareTo(b.$2.status.index));
  final idWidth = longest(rows.map((row) => row.$1.id));
  final messageWidth = longest(
    rows
        .where((row) => row.$2.status == .available)
        .map((row) => row.$2.message),
  );
  for (final (app, check) in rows) {
    if (check.status == .failed) {
      stderr.writeln('${app.id.padRight(idWidth)}  ✗ ${check.message}');
      continue;
    }
    final size = check.release?.size;
    print(
      [
        app.id.padRight(idWidth),
        check.message.padRight(messageWidth),
        if (size != null) formatSize(size).padLeft(8),
      ].join('  ').trimRight(),
    );
  }
  if (ids.isEmpty) printSummary(apps, checks);

  var failed = checks.where((check) => check.status == .failed).length;
  if (checkOnly) return failed == 0 ? 0 : 1;
  var updated = 0;
  final updates = rows.where((row) => row.$2.release != null).toList();
  for (final (index, (app, check)) in updates.indexed) {
    statusSubject = ' ${app.id} (${index + 1}/${updates.length})';
    try {
      await installUpdate(app, check.release!);
      print('✓ ${app.id}: ${check.message}');
      updated++;
    } on Exception catch (e) {
      stderr.writeln('✗ ${app.id}: $e');
      failed++;
    }
  }
  if (updates.isNotEmpty && updated + failed > 1) {
    print('$updated updated${failed > 0 ? ', $failed failed' : ''}');
  }
  return failed == 0 ? 0 : 1;
}

/// Shows what changed in the available update, or else in the installed build.
Future<void> printChangelog(App app) async {
  showStatus('Looking for the changelog…');
  try {
    final check = await checkForUpdate(app, reuse: true);
    if (check.status == .failed) throw KuriException(check.message);
    final release = check.release;
    final version = release?.version ?? app.current.version;
    final text =
        await findChangelog(
          app.updateInfo ?? '',
          version,
          release?.url,
        ).timeout(
          const Duration(seconds: 30),
          onTimeout: () => throw KuriException('the server did not answer'),
        );
    if (text == null) {
      throw KuriException('no changelog found for ${app.id} $version');
    }
    print("What's new in ${app.name} $version\n\n$text");
  } finally {
    showStatus(null);
  }
}

void printSummary(List<App> apps, List<UpdateCheck> checks) {
  Iterable<String> having(UpdateStatus status) => [
    for (final (index, app) in apps.indexed)
      if (checks[index].status == status) app.id,
  ];
  final current = having(.current);
  if (current.isNotEmpty) print('${current.length} up to date');
  for (final (label, ids) in [
    ('Skipped after a rollback', having(.skipped)),
    ('Pinned', having(.pinned)),
    ('No update source', having(.noSource)),
  ]) {
    if (ids.isNotEmpty) print('$label: ${ids.join(', ')}');
  }
}

int longest(Iterable<String> texts) =>
    texts.fold(0, (width, text) => max(width, text.length));

void printList(List<App> apps, {required bool json}) {
  if (json) return print(jsonEncode(apps));
  if (apps.isEmpty) return print('No apps installed');
  final width = longest(apps.map((app) => app.id));
  for (final app in apps) {
    final pinned = app.pinned ? '  (pinned)' : '';
    final found = app.lastCheck?.update;
    final update = found == null
        ? ''
        : '  (${found.version ?? 'new build'} available)';
    print('${app.id.padRight(width)}  ${app.current.version}$pinned$update');
  }
}

void printInfo(App app, {required bool json}) {
  if (json) return print(jsonEncode(app));
  print('''
Name:      ${app.name}
Version:   ${app.current.version}${app.pinned ? ' (pinned)' : ''}
Previous:  ${app.previous?.version ?? 'none'}
Source:    ${app.source}
Size:      ${formatSize(app.size)}
Updated:   ${app.updatedAt.toString().split('.').first}
File:      ${app.file.path}''');
}
