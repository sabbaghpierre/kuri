import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'app.dart';
import 'appimage.dart';
import 'common.dart';

final applicationsDir = p.join(dataHome, 'applications');

/// The menu entry and icon shipped inside an AppImage.
class DesktopEntry {
  DesktopEntry._(this.fileName, this.content, this.icon);

  final String fileName;
  final String content;
  final File? icon;

  String? get name => _value('Name');
  String? get version => _value('X-AppImage-Version');
  String? get windowClass => _value('StartupWMClass');

  String? _value(String key) {
    final match = RegExp(
      '^${RegExp.escape(key)}[ \\t]*=[ \\t]*(.+)\$',
      multiLine: true,
    ).firstMatch(content);
    return match?[1]!.trim();
  }

  static Future<DesktopEntry> read(
    AppImage image,
    Directory workDir, {
    required String fallbackName,
  }) async {
    await image.makeExecutable();
    final file = await image.extractDesktopFile(workDir);
    if (file == null) print('No menu entry found inside; using a basic one');
    final entry = DesktopEntry._(
      file == null ? '$fallbackName.desktop' : p.basename(file.path),
      file?.readAsStringSync(encoding: lenientUtf8) ??
          '[Desktop Entry]\nType=Application\nName=$fallbackName\nExec=app\n',
      null,
    );
    final iconName = entry._value('Icon');
    for (final path in [
      '.DirIcon',
      if (iconName != null) ...[
        '$iconName.svg',
        '$iconName.png',
        '$iconName.svgz',
      ],
    ]) {
      final icon = await image.extractFile(path, workDir);
      if (icon == null) continue;
      _unpack(icon);
      if (_iconExtension(icon) != null) {
        return DesktopEntry._(entry.fileName, entry.content, icon);
      }
    }
    return entry;
  }

  /// Unpacks a compressed SVG; anything else stays as it is.
  static void _unpack(File icon) {
    try {
      final unpacked = gzip.decode(icon.readAsBytesSync());
      icon.deleteSync(); // It may be read-only.
      icon.writeAsBytesSync(unpacked);
    } on FormatException {
      return;
    }
  }

  static String? _iconExtension(File icon) {
    final start = latin1.decode(icon.readAsBytesSync().take(1024).toList());
    if (start.startsWith('\x89PNG')) return 'png';
    if (start.contains('<svg') || start.startsWith(RegExp('<[?!]'))) {
      return 'svg';
    }
    return null;
  }

  /// Writes the menu entry, icon and terminal command for [app].
  Future<void> install(App app) async {
    final icon = this.icon;
    if (icon != null) {
      final path = p.join(app.dir.path, 'icon.${_iconExtension(icon)}');
      icon.copySync(path);
      app.icon = path;
    }
    // Wayland matches windows to entries by file name, so keep the original
    // one unless it would replace or hide another app's entry.
    app.desktopFile ??= p.join(
      applicationsDir,
      _isTaken(fileName) ? 'kuri-${app.id}.desktop' : fileName,
    );
    app.windowClass = windowClass ?? p.basenameWithoutExtension(fileName);

    Directory(applicationsDir).createSync(recursive: true);
    File(app.desktopFile!).writeAsStringSync(_render(app));
    app.save();
    _linkCommand(app);
    await refreshMenu();
  }

  static bool _isTaken(String fileName) {
    final system = Platform.environment['XDG_DATA_DIRS'] ?? '';
    final dirs = system.isEmpty ? '/usr/local/share:/usr/share' : system;
    return [
      dataHome,
      ...dirs.split(':'),
    ].any((dir) => exists(p.join(dir, 'applications', fileName)));
  }

  String _render(App app) {
    final replaced = {
      'TryExec',
      'DBusActivatable',
      'StartupWMClass',
      if (app.icon != null) 'Icon',
    };
    // Optional env prefix, then the command to replace, then its arguments.
    final command = RegExp(
      r'^Exec\s*=\s*((?:env\s+)?(?:[A-Za-z_]\w*=\S*\s+)*)(?:"[^"]*"|\S+)(.*)$',
    );
    final lines = <String>[];
    for (final line in const LineSplitter().convert(content)) {
      if (replaced.contains(line.split('=').first.trim())) continue;
      lines.add(
        line.replaceFirstMapped(
          command,
          (match) => 'Exec=${match[1]}"${app.file.path}"${match[2]}',
        ),
      );
      if (line.trim() == '[Desktop Entry]') {
        lines.add('StartupWMClass=${app.windowClass}');
        if (app.icon != null) lines.add('Icon=${app.icon}');
      }
    }
    return '${lines.join('\n')}\n';
  }

  static void _linkCommand(App app) {
    if (app.ownsCommand) return;
    final conflict = commandConflict(app);
    if (conflict != null) {
      return print('Skipped the "${app.id}" command: $conflict already exists');
    }
    app.command.createSync(app.file.path, recursive: true);
  }
}

/// Finds an unrelated command that [app]'s command would replace or hide.
String? commandConflict(App app) {
  final path = (Platform.environment['PATH'] ?? '').split(':');
  return {binDir, ...path}
      .where((dir) => dir.isNotEmpty)
      .map((dir) => p.join(dir, app.id))
      .where(exists)
      .firstOrNull;
}

Future<void> refreshMenu() async {
  try {
    await Process.run('update-desktop-database', [applicationsDir]);
  } on ProcessException {
    // Optional tool: without it, file associations update at next login.
  }
}
