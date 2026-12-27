import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:nocterm/nocterm.dart' hide App;

import 'app.dart';

/// Shows an app's icon, or its first letter when the icon cannot be drawn.
class AppIcon extends StatelessComponent {
  const AppIcon(this.app, {super.key, required this.width});

  final App app;

  /// In terminal cells, which are about twice as tall as they are wide.
  final int width;

  @override
  Component build(BuildContext context) {
    final height = width ~/ 2;
    final letter = Container(
      width: width.toDouble(),
      height: height.toDouble(),
      color: const Color.fromRGB(164, 72, 42),
      child: Center(
        child: Text(
          app.id[0].toUpperCase(),
          style: const TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
    );
    final icon = app.icon;
    if (icon == null) return letter;
    // Block characters show one pixel per column and two per row.
    final pixels = _protocol == ImageProtocol.unicodeBlocks ? width : 128;
    // ignore: experimental_member_use
    return Image(
      image: _IconImage(icon, pixels, app.updatedAt),
      width: width,
      height: height,
      protocol: _protocol,
      placeholder: letter,
      errorWidget: letter,
    );
  }
}

/// nocterm's own detection expects Sixel from every xterm-like terminal, which
/// prints garbage in many of them, and its Sixel images erase nearby text.
final ImageProtocol _protocol = () {
  final env = Platform.environment;
  final names = '${env['TERM']} ${env['TERM_PROGRAM']}'.toLowerCase();
  if (env.containsKey('TMUX') ||
      env.containsKey('ZELLIJ') ||
      names.contains('screen')) {
    return ImageProtocol.unicodeBlocks;
  }
  if (names.contains(RegExp('kitty|ghostty|wezterm'))) {
    return ImageProtocol.kitty;
  }
  return ImageProtocol.unicodeBlocks;
}();

class _IconImage extends ImageProvider {
  const _IconImage(this.path, this.size, this.updatedAt);

  final String path;
  final int size;
  final DateTime updatedAt;

  @override
  Future<ImageData> resolve() {
    final path = this.path, size = this.size;
    return Isolate.run(() => _load(path, size));
  }

  static Future<ImageData> _load(String path, int size) async {
    final bytes = path.endsWith('.svg')
        ? await _renderSvg(path)
        : await File(path).readAsBytes();
    final decoded = img.decodeImage(bytes);
    if (decoded == null) throw FormatException('unreadable icon', path);
    final resized = img.copyResize(
      decoded.convert(format: img.Format.uint8, numChannels: 4),
      width: size,
      height: size,
      interpolation: img.Interpolation.average,
    );
    if (_protocol == ImageProtocol.unicodeBlocks) {
      // Blocks blend with black, so soft edges would get dark fringes.
      for (final pixel in resized) {
        pixel.a = pixel.a < 128 ? 0 : 255;
      }
    } else {
      // nocterm leaves old text under images, so cover it with a solid tile.
      for (final pixel in resized) {
        final opacity = pixel.a / 255;
        num blend(num color) => color * opacity + 45 * (1 - opacity);
        pixel.setRgba(blend(pixel.r), blend(pixel.g), blend(pixel.b), 255);
      }
    }
    return ImageData(
      pixels: resized.getBytes(order: img.ChannelOrder.rgba),
      width: size,
      height: size,
    );
  }

  /// Needs librsvg's optional command; without it the letter is shown.
  static Future<Uint8List> _renderSvg(String path) async {
    final result = await Process.run('rsvg-convert', [
      '--width=128',
      '--height=128',
      path,
    ], stdoutEncoding: null);
    return Uint8List.fromList(result.stdout as List<int>);
  }

  @override
  bool operator ==(Object other) =>
      other is _IconImage &&
      other.path == path &&
      other.size == size &&
      other.updatedAt == updatedAt;

  @override
  int get hashCode => Object.hash(path, size, updatedAt);
}
