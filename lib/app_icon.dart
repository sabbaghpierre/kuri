import 'dart:io';
import 'dart:isolate';

import 'package:image/image.dart' as img;
import 'package:nocterm/nocterm.dart' hide App;

import 'app.dart';
import 'svg.dart';

/// Whether the terminal can show real images; set by [detectImages].
bool _showsImages = false;

/// Asks the terminal whether it supports Kitty's image protocol. Its name says
/// too little: Zellij, for example, depends on the terminal it runs in.
/// Call this before anything else reads the keyboard.
void detectImages() {
  // These would show the question as the window title.
  final env = Platform.environment;
  if (env.containsKey('TMUX') || env.containsKey('STY')) return;

  String stty(String arguments) => Process.runSync('sh', [
    '-c',
    'stty $arguments </dev/tty',
  ]).stdout.toString().trim();

  final settings = stty('-g');
  stty('-icanon -echo min 0 time 10'); // Reading gives up after a second.
  try {
    // Every terminal answers the second question, so the wait ends there. The
    // line is cleared for terminals that print the first one.
    stdout.write('\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\\x1b[c\r\x1b[K');
    var answer = '';
    while (!answer.contains(RegExp(r'\x1b\[\?[\d;]*c'))) {
      final byte = stdin.readByteSync();
      if (byte < 0) break;
      answer += String.fromCharCode(byte);
    }
    _showsImages = answer.contains('_Gi=31;OK');
  } finally {
    stty(settings);
  }
}

/// Shows an app's icon, or its first letter when the icon cannot be drawn.
class AppIcon extends StatelessComponent {
  const AppIcon(
    this.app, {
    super.key,
    required this.width,
    this.pixelated = false,
  });

  /// In terminal cells, which are about twice as tall as they are wide.
  final int width;

  final App app;

  /// Whether to draw with block characters even if real images are possible.
  final bool pixelated;

  @override
  Component build(BuildContext context) {
    final height = width ~/ 2;
    final letter = Container(
      width: 1.0 * width,
      height: 1.0 * height,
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
    final asBlocks = pixelated || !_showsImages;
    // Block characters show one pixel per column and two per row.
    final size = asBlocks ? width : 160;
    // ignore: experimental_member_use
    return Image(
      image: _IconImage(icon, app.updatedAt, size, asBlocks: asBlocks),
      width: width,
      height: height,
      protocol: asBlocks ? ImageProtocol.unicodeBlocks : ImageProtocol.kitty,
      // Empty, because old text would show through a transparent image.
      placeholder: SizedBox(width: 1.0 * width, height: 1.0 * height),
      errorWidget: letter,
    );
  }
}

class _IconImage extends ImageProvider {
  const _IconImage(
    this.path,
    this.updatedAt,
    this.size, {
    required this.asBlocks,
  });

  final String path;
  final DateTime updatedAt;
  final int size;
  final bool asBlocks;

  @override
  Future<ImageData> resolve() {
    final path = this.path, size = this.size, asBlocks = this.asBlocks;
    return Isolate.run(() => _load(path, size, asBlocks));
  }

  static Future<ImageData> _load(String path, int size, bool asBlocks) async {
    final bytes = await File(path).readAsBytes();
    final decoded = path.endsWith('.svg')
        ? drawSvg(bytes, 256)
        : img.decodeImage(bytes);
    if (decoded == null) throw FormatException('unreadable icon', path);
    final resized = img.copyResize(
      decoded.convert(format: img.Format.uint8, numChannels: 4),
      width: size,
      height: size,
      interpolation: decoded.width < size
          ? img.Interpolation.cubic
          : img.Interpolation.average,
    );
    if (asBlocks) {
      // Blocks blend with black, so soft edges would get dark fringes.
      for (final pixel in resized) {
        pixel.a = pixel.a < 128 ? 0 : 255;
      }
    }
    return ImageData(
      pixels: resized.getBytes(order: img.ChannelOrder.rgba),
      width: size,
      height: size,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is _IconImage &&
      other.path == path &&
      other.updatedAt == updatedAt &&
      other.size == size &&
      other.asBlocks == asBlocks;

  @override
  int get hashCode => Object.hash(path, updatedAt, size, asBlocks);
}
