import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:image/image.dart' as img;

(DynamicLibrary rsvg, DynamicLibrary cairo) _openLibraries() => (
  DynamicLibrary.open('librsvg-2.so.2'),
  DynamicLibrary.open('libcairo.so.2'),
);

bool canDrawSvg() {
  try {
    _openLibraries();
    return true;
  } on ArgumentError {
    return false;
  }
}

/// Draws an SVG in a square of [size] pixels, using the librsvg and cairo
/// libraries that most Linux desktops already have. Throws when it cannot.
img.Image drawSvg(Uint8List svg, int size) {
  final (rsvg, cairo) = _openLibraries();
  final load = rsvg
      .lookupFunction<
        Pointer Function(Pointer<Uint8>, Size, Pointer),
        Pointer Function(Pointer<Uint8>, int, Pointer)
      >('rsvg_handle_new_from_data');
  final render = rsvg
      .lookupFunction<
        Int32 Function(Pointer, Pointer, Pointer<Double>, Pointer),
        int Function(Pointer, Pointer, Pointer<Double>, Pointer)
      >('rsvg_handle_render_document');
  final createSurface = cairo
      .lookupFunction<
        Pointer Function(Int32, Int32, Int32),
        Pointer Function(int, int, int)
      >('cairo_image_surface_create');
  final createContext = cairo
      .lookupFunction<Pointer Function(Pointer), Pointer Function(Pointer)>(
        'cairo_create',
      );
  final pixelsOf = cairo
      .lookupFunction<
        Pointer<Uint8> Function(Pointer),
        Pointer<Uint8> Function(Pointer)
      >('cairo_image_surface_get_data');
  void Function(Pointer) release(DynamicLibrary library, String name) => library
      .lookupFunction<Void Function(Pointer), void Function(Pointer)>(name);

  return using((arena) {
    final input = arena<Uint8>(svg.length)
      ..asTypedList(svg.length).setAll(0, svg);
    final handle = load(input, svg.length, nullptr);
    if (handle == nullptr) throw const FormatException('unreadable SVG');
    arena.using(handle, release(rsvg, 'rsvg_handle_free'));

    const argb32 = 0;
    final surface = arena.using(
      createSurface(argb32, size, size),
      release(cairo, 'cairo_surface_destroy'),
    );
    final context = arena.using(
      createContext(surface),
      release(cairo, 'cairo_destroy'),
    );
    final viewport = arena<Double>(4); // x, y, width, height
    viewport[2] = viewport[3] = size.toDouble();
    if (render(handle, context, viewport, nullptr) == 0) {
      throw const FormatException('cannot draw SVG');
    }
    release(cairo, 'cairo_surface_flush')(surface);

    final image = img.Image.fromBytes(
      width: size,
      height: size,
      bytes: Uint8List.fromList(pixelsOf(surface).asTypedList(size * size * 4))
          .buffer,
      numChannels: 4,
      order: img.ChannelOrder.bgra,
    );
    // Cairo stores colors already multiplied by their opacity.
    for (final pixel in image) {
      if (pixel.a == 0) continue;
      final scale = 255 / pixel.a;
      pixel.setRgb(pixel.r * scale, pixel.g * scale, pixel.b * scale);
    }
    return image;
  });
}
