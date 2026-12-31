import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'common.dart';
import 'releases.dart';

const _patience = Duration(minutes: 1);

/// Downloads [release] to [destination]. An interrupted download continues
/// where it stopped, even when Kuri was closed in between.
Future<void> download(Release release, File destination) async {
  final folder = await Directory(p.join(kuriDir, 'downloads'))
      .create(recursive: true);
  _deleteAbandoned(folder);
  final name = sha1.convert(utf8.encode(release.id));
  final partial = File(p.join(folder.path, '$name.part'));
  final tag = File(p.join(folder.path, '$name.tag'));

  final output = await partial.open(mode: FileMode.append);
  try {
    try {
      await output.lock();
    } on FileSystemException {
      throw KuriException('another Kuri is already downloading this');
    }
    await _fetchPatiently(release, output, tag);
  } on FileSystemException {
    partial.deleteSync(); // Most likely it filled the disk.
    rethrow;
  } finally {
    showProgress(null);
    await output.close();
  }

  showStatus('Verifying$statusSubject…');
  if (tag.existsSync()) tag.deleteSync();
  final expected = release.digest;
  if (expected != null &&
      await digestOf(partial, expected.split(':').first) != expected) {
    partial.deleteSync();
    throw KuriException('checksum mismatch for ${release.url}');
  }
  try {
    partial.renameSync(destination.path);
  } on FileSystemException {
    // The destination is on another filesystem.
    partial
      ..copySync(destination.path)
      ..deleteSync();
  }
}

/// Reconnects when the connection drops, unless it keeps failing.
Future<void> _fetchPatiently(
  Release release,
  RandomAccessFile output,
  File tag,
) async {
  var furthest = await output.length();
  for (var failures = 1; ; failures++) {
    try {
      return await _fetchRest(release, output, tag);
    } on FileSystemException {
      rethrow; // For example, the disk is full.
    } on Exception catch (e) {
      if (e is! IOException && e is! TimeoutException) rethrow;
      final reached = await output.length();
      if (reached > furthest) {
        furthest = reached;
        failures = 1;
      }
      if (failures == 5) {
        throw KuriException(
          'the connection was lost; try again to continue the download',
        );
      }
      await Future<void>.delayed(Duration(seconds: 2 * failures));
    }
  }
}

/// Appends the part of [release] that [output] is missing. [tag] remembers
/// which file the server was sending, in case it is replaced in between.
Future<void> _fetchRest(
  Release release,
  RandomAccessFile output,
  File tag,
) async {
  var received = await output.length();
  final response = await httpGet(
    release.url,
    from: received,
  ).timeout(_patience);
  if (!{200, 206, 416}.contains(response.statusCode)) {
    throw KuriException('${release.url} returned HTTP ${response.statusCode}');
  }
  final headers = response.headers;
  final range = headers.value('content-range') ?? '';
  final currentTag = headers.value('etag') ?? headers.value('last-modified');

  if (received > 0) {
    final isComplete =
        response.statusCode == 416 && range == 'bytes */$received';
    if (isComplete && release.digest != null) {
      return response.listen(null).cancel();
    }
    final continues =
        response.statusCode == 206 &&
        range.startsWith('bytes $received-') &&
        currentTag != null &&
        tag.existsSync() &&
        tag.readAsStringSync() == currentTag;
    if (!continues) {
      await output.truncate(0);
      await output.setPosition(0);
      received = 0;
      if (response.statusCode != 200) {
        await response.listen(null).cancel();
        return _fetchRest(release, output, tag);
      }
    }
  }
  tag.writeAsStringSync(currentTag ?? '');

  final total = response.contentLength > 0
      ? received + response.contentLength
      : null;
  var shown = -1;
  await for (final chunk in response.timeout(_patience)) {
    await output.writeFrom(chunk);
    received += chunk.length;
    // Once per percent, or per megabyte when the size is unknown.
    final step = total == null ? received ~/ 1e6 : received * 100 ~/ total;
    if (step == shown) continue;
    shown = step;
    showProgress((received: received, total: total));
  }
}

/// Deletes partial downloads that nobody continued for a week.
void _deleteAbandoned(Directory folder) {
  final weekAgo = DateTime.now().subtract(const Duration(days: 7));
  for (final file in folder.listSync().whereType<File>()) {
    try {
      if (file.lastModifiedSync().isBefore(weekAgo)) file.deleteSync();
    } on FileSystemException {
      // Another Kuri deleted it first.
    }
  }
}
