import 'dart:io';

import 'package:path/path.dart' as p;

import 'app.dart';
import 'appimage.dart';
import 'common.dart';
import 'desktop.dart';
import 'releases.dart';

Future<void> add(String target, {String? name, String? asset}) =>
    withStaging((dir) async {
      final staged = File(p.join(dir.path, 'app.AppImage'));
      final local = File(target);
      Release? release;
      String? updateInfo;
      if (local.existsSync()) {
        await local.copy(staged.path);
      } else {
        final gitHub = await resolveGitHubTarget(target, asset: asset);
        if (gitHub != null) {
          (release, updateInfo) = gitHub;
        } else if (target.startsWith('https://')) {
          release = Release(id: target, url: Uri.parse(target));
        } else {
          throw KuriException('"$target" is not a file, URL or owner/repo');
        }
        await download(release, staged);
      }

      final image = AppImage.open(staged);
      final fileName = local.existsSync()
          ? p.basename(target)
          : Uri.parse(target).pathSegments.last;
      final entry = await DesktopEntry.read(
        image,
        dir,
        fallbackName: p.basenameWithoutExtension(fileName),
      );
      final displayName = entry.name ?? fileName;
      final id = _slug(name ?? displayName);
      if (App.all().any((app) => app.id == id)) {
        throw KuriException(
          '"$id" is already installed; update it, or pass --name',
        );
      }

      final app = App(
        id: id,
        name: displayName,
        updateInfo: updateInfo ?? image.updateInfo,
        updatedAt: DateTime.now(),
        current: Build(
          version:
              release?.version ??
              entry.version ??
              findVersion(fileName) ??
              'unknown',
          releaseId: release?.id,
          signingKey: image.signingKey,
        ),
      );
      app.dir.createSync(recursive: true);
      staged.renameSync(app.file.path);
      app.save();
      await entry.install(app);
      print('Installed ${app.name} ${app.current.version} as "$id"');
      if (app.updateInfo == null) {
        print('To get updates, run: kuri source $id <owner/repo | URL>');
      }
    });

String _slug(String text) {
  final slug = text
      .toLowerCase()
      .replaceAll(RegExp('[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-|-$'), '');
  if (slug.isEmpty) throw KuriException('choose a name with --name');
  return slug;
}

Future<void> adopt(List<String> dirs) async {
  final searched = dirs.isNotEmpty
      ? dirs
      : [
          for (final dir in ['Applications', 'AppImages', 'Downloads'])
            p.join(home, dir),
          p.join(home, 'Desktop'),
          p.join(home, 'bin'),
          binDir,
        ];
  final found = [
    for (final dir in searched.map(Directory.new))
      if (dir.existsSync())
        ...dir
            .listSync(followLinks: false)
            .whereType<File>()
            .where((f) => f.path.toLowerCase().endsWith('.appimage')),
  ];
  if (found.isEmpty) print('No AppImages found');
  for (final file in found) {
    if (!confirm('Adopt ${file.path}?')) continue;
    try {
      await add(file.path);
      print('The original is still at ${file.path}');
    } on KuriException catch (e) {
      print('Skipped: $e');
    }
  }
}

/// Chooses where [app] gets its updates from.
Future<void> setSource(App app, String target, {String? asset}) async {
  final Release release;
  final String updateInfo;
  if (target.endsWith('.zsync')) {
    updateInfo = 'zsync|$target';
    release = await resolve(updateInfo);
  } else {
    (release, updateInfo) =
        await resolveGitHubTarget(target, asset: asset) ??
        (throw KuriException(
          '"$target" is not a GitHub project, GitHub download or .zsync URL',
        ));
  }
  if (await app.isCurrent(release)) {
    app.current = Build(
      version: release.version ?? app.current.version,
      releaseId: release.id,
      signingKey: app.current.signingKey,
    );
  }
  app.updateInfo = updateInfo;
  app.save();
  print('${app.id}: updates now come from $target');
}

Future<void> update(App app, {required bool checkOnly}) async {
  final updateInfo = app.updateInfo;
  if (updateInfo == null) {
    return print('${app.id}: no update source; set one with kuri source');
  }
  if (app.pinned) return print('${app.id}: pinned at ${app.current.version}');

  final release = await resolve(updateInfo);
  if (await app.isCurrent(release)) return print('${app.id}: up to date');
  if (checkOnly) {
    final next = release.version ?? 'new build';
    return print('${app.id}: ${app.current.version} → $next');
  }

  await withStaging((dir) async {
    final staged = File(p.join(dir.path, 'app.AppImage'));
    await download(release, staged);
    final image = AppImage.open(staged);
    final oldKey = app.current.signingKey;
    if (oldKey != null &&
        image.signingKey != oldKey &&
        !confirm('${app.id}: the signing key changed. Update anyway?')) {
      throw KuriException('not updated: the signing key changed');
    }
    final entry = await DesktopEntry.read(image, dir, fallbackName: app.name);

    if (app.file.existsSync()) {
      app.file.renameSync(app.previousFile.path);
      app.previous = app.current;
    }
    staged.renameSync(app.file.path);
    final oldVersion = app.current.version;
    app.current = Build(
      version: release.version ?? entry.version ?? 'unknown',
      releaseId: release.id,
      signingKey: image.signingKey,
    );
    app.updatedAt = DateTime.now();
    app.save();
    await entry.install(app);
    print('${app.id}: $oldVersion → ${app.current.version}');
  });
}

Future<void> rollback(App app) async {
  final previous = app.previous;
  if (previous == null || !app.previousFile.existsSync()) {
    throw KuriException('${app.id} has no previous version');
  }
  final swap = '${app.file.path}.swap';
  if (app.file.existsSync()) app.file.renameSync(swap);
  app.previousFile.renameSync(app.file.path);
  if (exists(swap)) File(swap).renameSync(app.previousFile.path);
  app.previous = app.current;
  app.current = previous;
  app.pinned = true;
  app.updatedAt = DateTime.now();
  app.save();
  await integrate(app);
  print('${app.id}: back to ${previous.version} and pinned');
  print('Run "kuri unpin ${app.id}" to allow updates again');
}

/// Rebuilds the menu entry, icon and command from the installed AppImage.
Future<void> integrate(App app) => withStaging((dir) async {
  final entry = await DesktopEntry.read(
    AppImage.open(app.file),
    dir,
    fallbackName: app.name,
  );
  await entry.install(app);
});

Future<void> remove(App app, {required bool purge}) async {
  if (app.ownsCommand) app.command.deleteSync();
  final desktopFile = app.desktopFile;
  if (desktopFile != null && exists(desktopFile)) {
    File(desktopFile).deleteSync();
  }
  app.dir.deleteSync(recursive: true);
  await refreshMenu();
  print('Removed ${app.name}');
  if (!purge) return;

  final data = _dataDirs(app);
  if (data.isEmpty) return print('No app data found');
  print('Possible app data:\n${data.map((dir) => '  $dir').join('\n')}');
  if (confirm('Delete all of it permanently?')) {
    for (final dir in data) {
      Directory(dir).deleteSync(recursive: true);
    }
    print('Deleted');
  } else {
    print('Kept');
  }
}

/// Folders named exactly like the app, skipping ones that apps share.
List<String> _dataDirs(App app) {
  const shared = {
    'applications', 'autostart', 'dconf', 'flatpak', 'fontconfig', 'fonts', //
    'icons', 'keyrings', 'kuri', 'mime', 'systemd', 'themes', 'trash',
  };
  final names = {app.id, app.name.toLowerCase(), app.windowClass?.toLowerCase()}
    ..removeAll(shared);
  return [
    for (final root in {
      xdgDir('XDG_CONFIG_HOME', '.config'),
      xdgDir('XDG_CACHE_HOME', '.cache'),
      dataHome,
    }.map(Directory.new))
      if (root.existsSync())
        for (final dir
            in root.listSync(followLinks: false).whereType<Directory>())
          if (names.contains(p.basename(dir.path).toLowerCase())) dir.path,
  ];
}

/// Prints every problem found and returns how many remain.
Future<int> doctor({required bool fix}) async {
  var problems = 0;
  void report(String problem) {
    problems++;
    print('✗ $problem');
  }

  final path = (Platform.environment['PATH'] ?? '').split(':');
  if (!path.contains(binDir)) {
    report('$binDir is not on PATH, so app commands will not be found');
  }
  if (!exists('/dev/fuse'))
    report('/dev/fuse is missing: load the fuse module');
  if (![
    'fusermount',
    'fusermount3',
  ].any((tool) => path.any((dir) => exists(p.join(dir, tool))))) {
    report('fusermount is missing: install your distro\'s fuse3 package');
  }
  if (!await _hasLibFuse2()) {
    report(
      'libfuse.so.2 is missing, which many AppImages need: install libfuse2 '
      '(Debian, Ubuntu, openSUSE), fuse-libs (Fedora) or fuse2 (Arch)',
    );
  }

  for (final app in App.all()) {
    try {
      AppImage.open(app.file);
    } on Exception catch (e) {
      report('${app.id}: $e; remove it and add it again');
      continue;
    }
    final missing = [
      if (app.desktopFile == null || !exists(app.desktopFile!)) 'menu entry',
      if (app.icon != null && !exists(app.icon!)) 'icon',
      if (!app.ownsCommand && commandConflict(app) == null) 'command',
    ];
    if (missing.isEmpty) continue;
    if (fix) {
      await integrate(app);
      print('✓ ${app.id}: rebuilt the ${missing.join(', ')}');
    } else {
      report('${app.id}: no ${missing.join(', ')}; run kuri doctor --fix');
    }
  }

  final entries = Directory(applicationsDir);
  if (entries.existsSync()) {
    for (final file in entries.listSync().whereType<File>()) {
      if (!file.path.endsWith('.desktop')) continue;
      final target = RegExp(
        r'^Exec=.*?"?(/[^"\n]*?\.appimage)',
        multiLine: true,
        caseSensitive: false,
      ).firstMatch(file.readAsStringSync())?[1];
      if (target != null && !exists(target)) {
        report('${file.path} points to missing $target; delete the entry');
      }
    }
  }
  if (problems == 0) print('✓ Everything looks good');
  return problems;
}

Future<bool> _hasLibFuse2() async {
  for (final ldconfig in ['ldconfig', '/sbin/ldconfig']) {
    try {
      final result = await Process.run(ldconfig, ['-p']);
      return (result.stdout as String).contains('libfuse.so.2');
    } on ProcessException {
      continue;
    }
  }
  return false;
}
