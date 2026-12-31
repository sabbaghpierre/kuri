import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';

import 'app.dart';
import 'appimage.dart';
import 'common.dart';
import 'desktop.dart';
import 'download.dart';
import 'releases.dart';
import 'svg.dart';

Future<void> add(String target, {String? name, String? asset}) =>
    withStaging((dir) async {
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
      showStatus('Installing…');

      final image = AppImage.open(staged);
      final fileName = release?.assetName ?? p.basename(target);
      final entry = await DesktopEntry.read(
        image,
        dir,
        fallbackName: p.basenameWithoutExtension(fileName),
      );
      final displayName = entry.name ?? fileName;
      // The file name helps when the app name is in another alphabet.
      final id = [name ?? displayName, p.basenameWithoutExtension(fileName)]
          .map(_slug)
          .firstWhere(
            (slug) => slug.isNotEmpty,
            orElse: () => throw KuriException('choose a name with --name'),
          );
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

String _slug(String text) => text
    .toLowerCase()
    .replaceAll(RegExp('[^a-z0-9]+'), '-')
    .replaceAll(RegExp(r'^-|-$'), '');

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

enum UpdateStatus { available, current, skipped, pinned, noSource, failed }

typedef UpdateCheck = ({UpdateStatus status, String message, Release? release});

/// Looks for a newer build. Never throws, so many checks can run at once.
/// With [reuse], the result of a recent check is not looked up again.
Future<UpdateCheck> checkForUpdate(App app, {bool reuse = false}) async {
  UpdateCheck result(UpdateStatus status, String message, [Release? release]) =>
      (status: status, message: message, release: release);

  final updateInfo = app.updateInfo;
  if (updateInfo == null) {
    return result(.noSource, 'no update source; set one with kuri source');
  }
  if (app.pinned) return result(.pinned, 'pinned at ${app.current.version}');
  try {
    final last = reuse ? app.lastCheck : null;
    if (last != null && last.update == null) {
      return result(.current, 'up to date (${app.current.version})');
    }
    final found = last?.update;
    final release =
        found ??
        await resolve(updateInfo).timeout(
          const Duration(seconds: 30),
          onTimeout: () => throw KuriException('the server did not answer'),
        );
    final isCurrent = await app.isCurrent(release);
    final version = app.current.version;
    if (isCurrent ||
        release.isLookedBack && compareVersions(release.version, version) < 0) {
      app.lastCheck = found == null ? (update: null) : null;
      return result(.current, 'up to date ($version)');
    }
    if (await app.skips(release)) {
      app.lastCheck = null;
      final skipped = release.version ?? 'the version you left';
      return result(.skipped, 'skipping $skipped until a newer version is out');
    }
    // Saving a reused one again would make it look newly found.
    if (found == null) app.lastCheck = (update: release);
    final next = release.version ?? 'new build';
    return result(.available, '$version → $next', release);
  } catch (e) {
    return result(.failed, '$e');
  }
}

Future<void> installUpdate(App app, Release release) async {
  app.lastCheck = null; // If this fails, the next try looks again.
  await withStaging((dir) async {
    final staged = File(p.join(dir.path, 'app.AppImage'));
    await download(release, staged);
    showStatus('Installing$statusSubject…');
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
      app.skipsPrevious = false;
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
    showStatus(null);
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
  if (app.file.existsSync()) {
    app.noticeOwnUpdate();
    app.file.renameSync(swap);
  }
  app.previousFile.renameSync(app.file.path);
  if (exists(swap)) File(swap).renameSync(app.previousFile.path);
  app.previous = app.current;
  app.current = previous;
  app.skipsPrevious = !app.skipsPrevious;
  app.updatedAt = DateTime.now();
  app.save();
  await integrate(app);
  print('${app.id}: back to ${previous.version}');
  if (app.skipsPrevious) {
    print('The version you left is skipped until a newer one is out');
  }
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

/// Prints every problem found. Returns how many remain, and how many of those
/// Kuri can repair with [fix].
Future<({int problems, int repairable})> doctor({required bool fix}) async {
  var problems = 0, repairable = 0;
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

  final apps = App.all();
  if (apps.any((app) => app.icon?.endsWith('.svg') ?? false) && !canDrawSvg()) {
    report(
      'librsvg is missing, so Kuri cannot show some app icons: install '
      'librsvg2-2 (Debian, Ubuntu), librsvg2 (Fedora), librsvg-2-2 (openSUSE) '
      'or librsvg (Arch, Void)',
    );
  }

  for (final app in apps) {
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
      report('${app.id}: no ${missing.join(', ')}');
      repairable++;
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
  return (problems: problems, repairable: repairable);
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
