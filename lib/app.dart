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
      desktopFile = json['desktopFile'] as String?,
      windowClass = json['windowClass'] as String?,
      icon = json['icon'] as String?;

  final String id;
  final String name;
  String? updateInfo;
  Build current;
  Build? previous;
  DateTime updatedAt;
  bool pinned = false;
  String? desktopFile;
  String? windowClass;
  String? icon;

  static final _root = Directory(p.join(kuriDir, 'apps'));

  Directory get dir => Directory(p.join(_root.path, id));
  File get file => File(p.join(dir.path, '$id.AppImage'));
  File get previousFile => File(p.join(dir.path, 'previous.AppImage'));
  Link get command => Link(p.join(binDir, id));
  int get size => file.existsSync() ? file.lengthSync() : 0;

  bool get ownsCommand =>
      FileSystemEntity.isLinkSync(command.path) &&
      command.targetSync() == file.path;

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

  Future<bool> isCurrent(Release release) async {
    if (!file.existsSync()) return false;
    // Some apps replace their own file, which makes the saved details stale.
    if (file.lastModifiedSync().isAfter(updatedAt)) {
      current = Build(version: 'unknown', signingKey: current.signingKey);
      updatedAt = DateTime.now();
      save();
    }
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
    final path = p.join(dir.path, 'app.json');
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
    'path': file.path,
    'size': size,
    'desktopFile': desktopFile,
    'windowClass': windowClass,
    'icon': icon,
  };
}
