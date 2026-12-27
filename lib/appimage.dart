import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'common.dart';

/// A validated type 2 AppImage and the metadata embedded in its ELF header.
class AppImage {
  AppImage._(this.file, this.updateInfo, this.signingKey);

  final File file;

  /// For example `gh-releases-zsync|owner|repo|latest|App-*.AppImage.zsync`.
  final String? updateInfo;

  /// Fingerprint of the embedded public key. The signature is not verified.
  final String? signingKey;

  static AppImage open(File file) {
    final raf = file.openSync();
    try {
      Uint8List readAt(int offset, int size) {
        raf.setPositionSync(offset);
        return raf.readSync(size);
      }

      final header = readAt(0, 64);
      if (header.length < 64 ||
          latin1.decode(header.sublist(0, 4)) != '\x7fELF') {
        throw KuriException('${file.path} is not an AppImage');
      }
      final elf = ByteData.sublistView(header);
      final machine = Abi.current() == Abi.linuxArm64 ? 183 : 62;
      if (elf.getUint16(18, Endian.little) != machine) {
        throw KuriException('${file.path} is built for another CPU');
      }
      // Older runtimes ignore --appimage-extract and would launch the app.
      if (latin1.decode(header.sublist(8, 11)) != 'AI\x02') {
        throw KuriException('${file.path} is not a type 2 AppImage');
      }

      final sections = _readSections(elf, readAt);
      final updateInfo = _text(sections['.upd_info']);
      final key = _text(sections['.sig_key']);
      return AppImage._(
        file,
        updateInfo,
        key == null ? null : '${sha256.convert(utf8.encode(key))}',
      );
    } on RangeError {
      throw KuriException('${file.path} is damaged');
    } finally {
      raf.closeSync();
    }
  }

  static Map<String, Uint8List> _readSections(
    ByteData elf,
    Uint8List Function(int offset, int size) readAt,
  ) {
    final entrySize = elf.getUint16(58, Endian.little);
    final count = elf.getUint16(60, Endian.little);
    if (count == 0) return {};
    final table = ByteData.sublistView(
      readAt(elf.getUint64(40, Endian.little), entrySize * count),
    );
    Uint8List section(int index) => readAt(
      table.getUint64(index * entrySize + 24, Endian.little),
      table.getUint64(index * entrySize + 32, Endian.little),
    );

    final names = section(elf.getUint16(62, Endian.little));
    final sections = <String, Uint8List>{};
    for (var i = 0; i < count; i++) {
      final start = table.getUint32(i * entrySize, Endian.little);
      final name = latin1.decode(names.sublist(start, names.indexOf(0, start)));
      if (name == '.upd_info' || name == '.sig_key') {
        sections[name] = section(i);
      }
    }
    return sections;
  }

  static String? _text(Uint8List? section) {
    if (section == null) return null;
    final text = latin1.decode(section).split('\x00').first.trim();
    return text.isEmpty ? null : text;
  }

  Future<void> makeExecutable() => Process.run('chmod', ['755', file.path]);

  Future<File?> extractDesktopFile(Directory into) async {
    await _extract('*.desktop', into);
    final root = Directory(p.join(into.path, 'squashfs-root'));
    if (!root.existsSync()) return null;
    for (final entry in root.listSync(followLinks: false)) {
      if (entry.path.endsWith('.desktop')) {
        return extractFile(p.basename(entry.path), into);
      }
    }
    return null;
  }

  /// Extracts one file, following symlinks inside the image.
  Future<File?> extractFile(String path, Directory into) async {
    for (var hop = 0; hop < 5; hop++) {
      await _extract(path, into);
      final target = p.join(into.path, 'squashfs-root', path);
      switch (FileSystemEntity.typeSync(target, followLinks: false)) {
        case FileSystemEntityType.file:
          return File(target);
        case FileSystemEntityType.link:
          path = p.normalize(
            p.join(p.dirname(path), Link(target).targetSync()),
          );
          if (p.isAbsolute(path) || path.startsWith('..')) return null;
        default:
          return null;
      }
    }
    return null;
  }

  Future<void> _extract(String pattern, Directory into) => Process.run(
    file.absolute.path,
    ['--appimage-extract', pattern],
    workingDirectory: into.path,
  );
}
