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
  final dir = await root.createTemp('staging-');
  try {
    return await action(dir);
  } finally {
    await dir.delete(recursive: true);
  }
}

bool confirm(String question) {
  if (!stdin.hasTerminal) return false;
  stdout.write('$question [y/N] ');
  return stdin.readLineSync()?.trim().toLowerCase() == 'y';
}
