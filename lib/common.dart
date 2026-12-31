import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

class KuriException implements Exception {
  KuriException(this.message);
  final String message;

  @override
  String toString() => message;
}

final home = Platform.environment['HOME']!;
final dataHome = xdgDir('XDG_DATA_HOME', '.local/share');
final kuriDir = p.join(dataHome, 'kuri');
final binDir = p.join(home, '.local', 'bin');

String xdgDir(String variable, String fallback) {
  final value = Platform.environment[variable] ?? '';
  return value.isEmpty ? p.join(home, fallback) : value;
}

/// Reads text that other programs wrote, which may not be valid UTF-8.
const lenientUtf8 = Utf8Codec(allowMalformed: true);

bool exists(String path) =>
    FileSystemEntity.typeSync(path, followLinks: false) !=
    FileSystemEntityType.notFound;

/// [algorithm] is `sha256` or `sha1`; the result looks like `sha256:<hex>`.
Future<String> digestOf(File file, String algorithm) async {
  final result = await Process.run('${algorithm}sum', [file.path]);
  if (result.exitCode != 0) {
    throw KuriException('cannot read ${file.path}: ${result.stderr}');
  }
  return '$algorithm:${(result.stdout as String).split(' ').first}';
}

String formatSize(int bytes) => bytes >= 1e9
    ? '${(bytes / 1e9).toStringAsFixed(1)} GB'
    : '${(bytes / 1e6).toStringAsFixed(1)} MB';

/// Runs [action] in a temporary directory on the same filesystem as the apps,
/// so finished files can be moved into place atomically.
Future<T> withStaging<T>(Future<T> Function(Directory dir) action) async {
  final root = await Directory(kuriDir).create(recursive: true);
  // Clear what interrupted runs left behind, but not other running Kuris.
  for (final old in root.listSync().whereType<Directory>()) {
    final name = p.basename(old.path);
    if (name.startsWith('staging-') &&
        !Directory('/proc/${name.split('-')[1]}').existsSync()) {
      try {
        old.deleteSync(recursive: true);
      } on FileSystemException {
        // Another Kuri cleared it first.
      }
    }
  }
  final dir = await root.createTemp('staging-$pid-');
  try {
    return await action(dir);
  } finally {
    showStatus(null);
    await dir.delete(recursive: true);
  }
}

// How Kuri talks to the user while working. The TUI replaces these functions.

Future<bool> Function(String question) confirm = (question) async {
  if (!stdin.hasTerminal) return false;
  showStatus(null);
  stdout.write('$question [y/N] ');
  return stdin.readLineSync()?.trim().toLowerCase() == 'y';
};

/// Shows what is happening on a line that the next output replaces.
void Function(String? text) showStatus = (text) {
  if (!stdout.hasTerminal) return;
  // Without line wrapping, so that clearing one line is always enough.
  stdout.write('\r\x1b[K\x1b[?7l${text ?? ''}\x1b[?7h');
};

/// Follows the verb in the status line, such as " firefox (2/5)".
var statusSubject = '';

/// The [total] is null when the server does not tell it.
typedef Progress = ({int received, int? total});

/// Receives the download progress, then null when the download ends.
void Function(Progress? progress) showProgress = (progress) {
  if (progress == null) return showStatus(null);
  final (:received, :total) = progress;
  if (total == null) {
    return showStatus('Downloading$statusSubject  ${formatSize(received)}');
  }
  final percent = received * 100 ~/ total;
  final bar = ('█' * (percent ~/ 5)).padRight(20, '░');
  final sizes = '${formatSize(received)} / ${formatSize(total)}';
  showStatus('Downloading$statusSubject  $bar $percent%  $sizes');
};
