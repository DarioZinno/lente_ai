import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

/// Una pagina pronta per la lente: pixel a 1 bit (0 = nero, 1 = testo)
/// più un'immagine per l'anteprima nell'app.
class LensPage {
  final Uint8List indices;
  final int width;
  final int height;
  final ui.Image preview;
  LensPage(this.indices, this.width, this.height, this.preview);
}

/// Disegna il testo sul telefono, lo divide in righe e pagine
/// secondo dimensione del carattere, interlinea e area scelte.
class LensRenderer {
  final double fontSize;
  final double lineSpacing;
  final int width; // sempre multiplo di 8
  final int height;
  final double margin;

  LensRenderer({
    required this.fontSize,
    required this.lineSpacing,
    required int width,
    required this.height,
    this.margin = 6,
  }) : width = (width.clamp(64, 640) ~/ 8) * 8;

  static const _white = Color(0xFFFFFFFF);
  static const _black = Color(0xFF000000);

  TextStyle get _style => TextStyle(fontSize: fontSize, color: _white, height: 1.0);
  TextStyle get _smallStyle => TextStyle(fontSize: fontSize * 0.55, color: _white, height: 1.0);
  double get lineHeight => fontSize * lineSpacing;
  double get _footerHeight => fontSize * 0.55 + 4;

  TextPainter _painter(String s, TextStyle style) =>
      TextPainter(text: TextSpan(text: s, style: style), textDirection: TextDirection.ltr)..layout();

  double _measure(String s) => _painter(s, _style).width;

  /// Divide il testo in righe che stanno nella larghezza dell'area.
  List<String> wrap(String text) {
    final maxW = width - 2 * margin;
    final out = <String>[];
    for (final para in text.split('\n')) {
      final words = para.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
      if (words.isEmpty) continue; // le righe vuote sprecano spazio sulla lente
      var line = '';
      for (final w in words) {
        final candidate = line.isEmpty ? w : '$line $w';
        if (_measure(candidate) <= maxW) {
          line = candidate;
          continue;
        }
        if (line.isNotEmpty) out.add(line);
        // parola più lunga della riga: va spezzata
        var rest = w;
        while (rest.length > 1 && _measure(rest) > maxW) {
          var cut = rest.length - 1;
          while (cut > 1 && _measure(rest.substring(0, cut)) > maxW) {
            cut--;
          }
          out.add(rest.substring(0, cut));
          rest = rest.substring(cut);
        }
        line = rest;
      }
      if (line.isNotEmpty) out.add(line);
    }
    return out;
  }

  /// Raggruppa le righe in pagine (i "blocchi" da scorrere con il tap).
  List<List<String>> paginate(String text) {
    final lines = wrap(text);
    final usable = height - 2 * margin - _footerHeight;
    final perPage = (usable / lineHeight).floor().clamp(1, 100).toInt();
    final pages = <List<String>>[];
    for (var i = 0; i < lines.length; i += perPage) {
      pages.add(lines.sublist(i, (i + perPage).clamp(0, lines.length).toInt()));
    }
    if (pages.isEmpty) pages.add(['(risposta vuota)']);
    return pages;
  }

  /// Disegna una pagina. L'altezza si riduce al contenuto, così si trasferiscono meno dati.
  Future<LensPage> renderPage(List<String> lines, {String? footer}) async {
    final needed = 2 * margin + lines.length * lineHeight + (footer != null ? _footerHeight : 0);
    final h = needed.ceil().clamp(8, height).toInt();
    return _render(h, (canvas) {
      for (var i = 0; i < lines.length; i++) {
        final tp = _painter(lines[i], _style);
        tp.paint(canvas, Offset(margin, margin + i * lineHeight + (lineHeight - tp.height) / 2));
      }
      if (footer != null) {
        final tp = _painter(footer, _smallStyle);
        tp.paint(canvas, Offset(width - margin - tp.width, h - margin - tp.height));
      }
    });
  }

  /// Etichetta piccola per gli stati (es. "FOTO 2", "...").
  Future<LensPage> renderLabel(String text) async {
    final tp = _painter(text, _smallStyle);
    final h = (tp.height + 2 * margin).ceil();
    return _render(h, (canvas) => tp.paint(canvas, Offset(margin, margin)));
  }

  Future<LensPage> _render(int h, void Function(Canvas) draw) async {
    final recorder = ui.PictureRecorder();
    final rect = Rect.fromLTWH(0, 0, width.toDouble(), h.toDouble());
    final canvas = Canvas(recorder, rect);
    canvas.drawRect(rect, Paint()..color = _black);
    draw(canvas);
    final image = await recorder.endRecording().toImage(width, h);
    final bytes = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;

    // soglia a 1 bit: il display riceve solo "acceso" o "spento"
    final px = Uint8List(width * h);
    for (var i = 0; i < px.length; i++) {
      px[i] = bytes.getUint8(i * 4) > 110 ? 1 : 0;
    }
    return LensPage(px, width, h, image);
  }
}
