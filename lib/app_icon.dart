import 'dart:io';
import 'dart:isolate';

import 'package:image/image.dart' as img;
import 'package:nocterm/nocterm.dart';

import 'svg.dart';

/// Whether the terminal can show images; set by [detectImages].
bool showsImages = false;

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
    showsImages = answer.contains('_Gi=31;OK');
  } finally {
    stty(settings);
  }
}

/// Shows an image file, or nothing when it cannot be drawn.
class AppIcon extends StatelessComponent {
  const AppIcon(this.path, this.updatedAt, {super.key});

  final String path;
  final DateTime updatedAt;

  @override
  Component build(BuildContext context) {
    // Terminal cells are about twice as tall as they are wide.
    const width = 16, height = 8;
    // ignore: experimental_member_use
    return Image(
      image: _IconImage(path, updatedAt),
      width: width,
      height: height,
      protocol: ImageProtocol.kitty,
      placeholder: const SizedBox(width: 1.0 * width, height: 1.0 * height),
      errorWidget: const SizedBox(),
    );
  }
}

class _IconImage extends ImageProvider {
  const _IconImage(this.path, this.updatedAt);

  final String path;
  final DateTime updatedAt;

  @override
  Future<ImageData> resolve() {
    final path = this.path;
    return Isolate.run(() => _load(path));
  }

  static Future<ImageData> _load(String path) async {
    const size = 160;
    final bytes = await File(path).readAsBytes();
    final decoded = path.endsWith('.svg')
        ? drawSvg(bytes, size)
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
    return ImageData(
      pixels: resized.getBytes(order: img.ChannelOrder.rgba),
      width: size,
      height: size,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is _IconImage && other.path == path && other.updatedAt == updatedAt;

  @override
  int get hashCode => Object.hash(path, updatedAt);
}
