import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';

import 'app.dart';
import 'appimage.dart';
import 'common.dart';
import 'desktop.dart';
import 'releases.dart';

Future<void> add(String target, {String? name, String? asset}) => withStaging((
  dir,
) async {
  final staged = File(p.join(dir.path, 'app.AppImage'));
  final local = File(target);
  Release? release;
  String? updateInfo;
  if (local.existsSync()) {
    await local.copy(staged.path);
  } else {
    (release, updateInfo) = await resolveTarget(target, asset: asset);
    await download(release, staged);
  }

  final image = AppImage.open(staged);
  final fileName = release?.url.pathSegments.lastOrNull ?? p.basename(target);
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
      digest: release?.digest,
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
    if (!await confirm('Adopt ${file.path}?')) continue;
    try {
      await add(file.path);
      print('The original is still at ${file.path}');
    } on Exception catch (e) {
      print('Skipped: $e');
    }
  }
}

/// Chooses where [app] gets its updates from.
Future<void> setSource(App app, String target, {String? asset}) async {
  final (release, updateInfo) = await resolveTarget(target, asset: asset);
  if (updateInfo == null) {
    throw KuriException(
      'that link is for one fixed version; use a "latest" link or the '
      'download page instead',
    );
  }
  // Forget the old source's details, then see if this file is its latest.
  app.current = Build(
    version: app.current.version,
    signingKey: app.current.signingKey,
  );
  await app.isCurrent(release);
  app.updateInfo = updateInfo;
  app.save();
  print('${app.id}: updates now come from $target');
}

typedef UpdateCheck = ({Release? release, String message, bool failed});

/// Looks for a newer build. Never throws, so many checks can run at once.
Future<UpdateCheck> checkForUpdate(App app) async {
  UpdateCheck skip(String message) =>
      (release: null, message: message, failed: false);

  final updateInfo = app.updateInfo;
  if (updateInfo == null) {
    return skip('no update source; set one with kuri source');
  }
  if (app.pinned) return skip('pinned at ${app.current.version}');
  try {
    final release = await resolve(updateInfo).timeout(
      const Duration(seconds: 30),
      onTimeout: () => throw KuriException('the server did not answer'),
    );
    if (await app.isCurrent(release)) {
      return skip('up to date (${formatSize(app.size)})');
    }
    final next = release.version ?? 'new build';
    final size = release.size;
    final download = size == null ? '' : ' (${formatSize(size)})';
    return (
      release: release,
      message: '${app.current.version} → $next$download',
      failed: false,
    );
  } catch (e) {
    return (release: null, message: '$e', failed: true);
  }
}

Future<void> installUpdate(App app, Release release) async {
  await withStaging((dir) async {
    final staged = File(p.join(dir.path, 'app.AppImage'));
    await download(release, staged);
    final image = AppImage.open(staged);
    final oldKey = app.current.signingKey;
    if (oldKey != null &&
        image.signingKey != oldKey &&
        !await confirm('${app.id}: the signing key changed. Update anyway?')) {
      throw KuriException('not updated: the signing key changed');
    }
    final entry = await DesktopEntry.read(image, dir, fallbackName: app.name);

    if (app.file.existsSync()) {
      app.file.renameSync(app.previousFile.path);
      app.previous = app.current;
    }
    staged.renameSync(app.file.path);
    app.current = Build(
      version: release.version ?? entry.version ?? 'unknown',
      releaseId: release.id,
      digest: release.digest,
      signingKey: image.signingKey,
    );
    app.updatedAt = DateTime.now();
    app.save();
    await entry.install(app);
    print('${app.id}: updated');
  });
}

/// Replaces the running Kuri program with the latest release.
Future<void> selfUpdate(String version, {required bool checkOnly}) async {
  if (version == 'dev') {
    throw KuriException('this is a development build; it cannot update itself');
  }
  final release = await resolveKuri();
  if (Version.parse(release.version!) <= Version.parse(version)) {
    return print('kuri: up to date ($version)');
  }
  print('kuri: $version → ${release.version}');
  if (checkOnly) return;

  final program = Platform.resolvedExecutable;
  final staged = File('$program.new'); // Same folder, so the swap is atomic.
  try {
    await download(release, staged);
    await Process.run('chmod', ['755', staged.path]);
    final trial = await Process.run(staged.path, ['--version']);
    if (trial.exitCode != 0) {
      throw KuriException('not updated: the new version does not run here');
    }
    staged.renameSync(program);
  } finally {
    if (staged.existsSync()) staged.deleteSync();
  }
  print('kuri: updated');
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
  if (await confirm('Delete all of it permanently?')) {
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
  if (!path.map(p.normalize).contains(binDir)) {
    report('$binDir is not on PATH, so app commands will not be found');
  }
  // Not exists(): Dart reports device files as having no type.
  if (!File('/dev/fuse').existsSync()) {
    report('/dev/fuse is missing: run sudo modprobe fuse');
  }
  if (![
    'fusermount',
    'fusermount3',
  ].any((tool) => path.any((dir) => exists(p.join(dir, tool))))) {
    report('fusermount is missing: install your distro\'s fuse3 package');
  }
  if (!await _hasLibFuse2()) {
    report(
      'libfuse.so.2 is missing, which many AppImages need: install libfuse2 '
      '(Debian, Ubuntu, openSUSE), fuse-libs (Fedora), fuse2 (Arch) or fuse (Void)',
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
      final match = RegExp(
        r'^Exec=.*?(?:"(/[^"\n]+\.appimage)"|(?<=[=\s])(/[^\s"]+\.appimage)(?!\S))',
        multiLine: true,
        caseSensitive: false,
      ).firstMatch(file.readAsStringSync(encoding: lenientUtf8));
      final target = match?[1] ?? match?[2];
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
