import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'common.dart';
import 'releases.dart';

class Build {
  Build({
    required this.version,
    this.releaseId,
    this.signingKey,
    String? digest,
  }) : digests = {if (digest != null) digest.split(':').first: digest};

  Build.fromJson(Map<String, dynamic> json)
    : version = json['version'] as String,
      releaseId = json['releaseId'] as String?,
      signingKey = json['signingKey'] as String?,
      digests = {...?(json['digests'] as Map?)?.cast<String, String>()};

  final String version;
  final String? releaseId;
  final String? signingKey;

  /// Known checksums by algorithm, so large files are hashed only once.
  final Map<String, String> digests;

  Map<String, dynamic> toJson() => {
    'version': version,
    'releaseId': releaseId,
    'signingKey': signingKey,
    'digests': digests,
  };
}

/// An installed app. Everything Kuri knows about it lives in [dir].
class App {
  App({
    required this.id,
    required this.name,
    required this.current,
    required this.updatedAt,
    this.updateInfo,
  });

  App.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      name = json['name'] as String,
      current = Build.fromJson(json['current'] as Map<String, dynamic>),
      previous = json['previous'] == null
          ? null
          : Build.fromJson(json['previous'] as Map<String, dynamic>),
      updateInfo = json['updateInfo'] as String?,
      updatedAt = DateTime.parse(json['updatedAt'] as String),
      pinned = json['pinned'] as bool,
      skipsPrevious = json['skipsPrevious'] as bool? ?? _wasRolledBack(json),
      desktopFile = json['desktopFile'] as String?,
      windowClass = json['windowClass'] as String?,
      icon = json['icon'] as String?;

  /// Before 0.2.1 a rollback only pinned the app.
  static bool _wasRolledBack(Map<String, dynamic> json) =>
      json['pinned'] as bool &&
      json['previous'] != null &&
      compareVersions(
            (json['previous'] as Map)['version'] as String,
            (json['current'] as Map)['version'] as String,
          ) >
          0;

  final String id;
  final String name;
  String? updateInfo;
  Build current;
  Build? previous;
  DateTime updatedAt;
  bool pinned = false;

  /// Set by a rollback: [previous] is the newer build that the user left.
  bool skipsPrevious = false;
  String? desktopFile;
  String? windowClass;
  String? icon;

  static final _root = Directory(p.join(kuriDir, 'apps'));

  Directory get dir => Directory(p.join(_root.path, id));
  File get file => File(p.join(dir.path, '$id.AppImage'));
  File get _json => File(p.join(dir.path, 'app.json'));
  File get _lastCheck => File(p.join(dir.path, 'update.json'));
  File get previousFile => File(p.join(dir.path, 'previous.AppImage'));
  Link get command => Link(p.join(binDir, id));
  int get size => file.existsSync() ? file.lengthSync() : 0;

  bool get ownsCommand =>
      FileSystemEntity.isLinkSync(command.path) &&
      command.targetSync() == file.path;

  /// The update source in words.
  String get source => switch (updateInfo?.split('|')) {
    null => 'none',
    ['gh-releases-zsync', final owner, final repo, ...] =>
      'GitHub $owner/$repo',
    [_, final url, ...] => url,
    final other => other.join('|'),
  };

  /// Whether the user rolled back from [release].
  Future<bool> skips(Release release) async {
    final left = previous;
    if (!skipsPrevious || left == null || !previousFile.existsSync()) {
      return false;
    }
    if (left.releaseId == release.id) return true;
    final digest = release.digest;
    if (digest == null) {
      return release.size == previousFile.lengthSync() &&
          (left.releaseId == null || left.version == release.version);
    }
    final algorithm = digest.split(':').first;
    if (!left.digests.containsKey(algorithm)) {
      left.digests[algorithm] = await digestOf(previousFile, algorithm);
      save();
    }
    return left.digests[algorithm] == digest;
  }

  /// What the last check found, unless the app changed since then. An update is
  /// remembered for an hour, and that there was none for ten minutes.
  ({Release? update})? get lastCheck {
    try {
      if (!_lastCheck.existsSync()) return null;
      final checkedAt = _lastCheck.lastModifiedSync();
      if (checkedAt.isBefore(_json.lastModifiedSync()) ||
          file.existsSync() && file.lastModifiedSync().isAfter(updatedAt)) {
        return null;
      }
      final json =
          jsonDecode(_lastCheck.readAsStringSync()) as Map<String, dynamic>;
      if (json['updateInfo'] != updateInfo) return null;
      final update = json['update'] as Map<String, dynamic>?;
      if (update == null && !file.existsSync()) return null;
      final age = DateTime.now().difference(checkedAt);
      // The age is negative when the clock was set back.
      if (age.isNegative || age > Duration(minutes: update == null ? 10 : 60)) {
        return null;
      }
      return (update: update == null ? null : Release.fromJson(update));
    } on FormatException {
      return null; // Another Kuri is writing it.
    } on FileSystemException {
      return null; // Another Kuri deleted it.
    }
  }

  set lastCheck(({Release? update})? check) {
    try {
      if (check != null) {
        _lastCheck.writeAsStringSync(
          jsonEncode({'updateInfo': updateInfo, 'update': check.update}),
        );
      } else if (_lastCheck.existsSync()) {
        _lastCheck.deleteSync();
      }
    } on FileSystemException {
      // The next update just looks again.
    }
  }

  static List<App> all() {
    if (!_root.existsSync()) return [];
    return [
      for (final dir in _root.listSync().whereType<Directory>())
        if (File(p.join(dir.path, 'app.json')) case final json
            when json.existsSync())
          App.fromJson(
            jsonDecode(json.readAsStringSync()) as Map<String, dynamic>,
          ),
    ]..sort((a, b) => a.id.compareTo(b.id));
  }

  static App find(String id) =>
      all().where((app) => app.id == id).firstOrNull ??
      (throw KuriException('"$id" is not installed; see kuri list'));

  /// Some apps replace their own file, which makes the saved details stale.
  void noticeOwnUpdate() {
    if (!file.lastModifiedSync().isAfter(updatedAt)) return;
    current = Build(version: 'unknown', signingKey: current.signingKey);
    skipsPrevious = false;
    updatedAt = DateTime.now();
    save();
  }

  Future<bool> isCurrent(Release release) async {
    if (!file.existsSync()) return false;
    noticeOwnUpdate();
    if (current.releaseId == release.id) return true;

    final digest = release.digest;
    if (digest == null) {
      // For a file of unknown origin, an equal size is the best evidence.
      if (current.releaseId != null || release.size != size) return false;
    } else {
      final algorithm = digest.split(':').first;
      if (!current.digests.containsKey(algorithm)) {
        current.digests[algorithm] = await digestOf(file, algorithm);
        save();
      }
      if (current.digests[algorithm] != digest) return false;
    }
    current = Build(
      version: release.version ?? current.version,
      releaseId: release.id,
      digest: digest,
      signingKey: current.signingKey,
    );
    save();
    return true;
  }

  void save() {
    final path = _json.path;
    // Renaming replaces the old file in one step, so it is never half-written.
    File('$path.$pid')
      ..writeAsStringSync(const JsonEncoder.withIndent('  ').convert(toJson()))
      ..renameSync(path);
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'current': current,
    'previous': previous,
    'updateInfo': updateInfo,
    'updatedAt': updatedAt.toIso8601String(),
    'pinned': pinned,
    'skipsPrevious': skipsPrevious,
    'path': file.path,
    'size': size,
    'desktopFile': desktopFile,
    'windowClass': windowClass,
    'icon': icon,
  };
}
