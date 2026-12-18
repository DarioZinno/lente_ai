import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Parametri per [processPhoto] (passati a compute(), quindi in un solo oggetto).
class PhotoJob {
  final Uint8List jpeg;
  final int rotation; // gradi in più: 0, 90, 180, 270
  final bool enhance; // bianco e nero, contrasto e nitidezza per i documenti
  const PhotoJob(this.jpeg, {this.rotation = 0, this.enhance = false});
}

/// Gira la foto e, per i documenti, la rende più leggibile:
/// - bianco e nero;
/// - livelli allungati: l'1% più scuro diventa nero e l'1% più chiaro bianco
///   (le foto degli occhiali escono spesso grigie e poco contrastate);
/// - una leggera maschera di nitidezza.
/// Se qualcosa va storto restituisce la foto originale.
Uint8List processPhoto(PhotoJob job) {
  if (job.rotation % 360 == 0 && !job.enhance) return job.jpeg;
  try {
    var image = img.decodeJpg(job.jpeg);
    if (image == null) return job.jpeg;

    if (job.rotation % 360 != 0) {
      image = img.copyRotate(image, angle: job.rotation % 360);
    }

    if (job.enhance) {
      image = img.grayscale(image);

      final hist = List<int>.filled(256, 0);
      for (final p in image) {
        hist[p.r.toInt().clamp(0, 255)]++;
      }
      final total = image.width * image.height;
      var lo = 0, hi = 255, acc = 0;
      for (var i = 0; i < 256; i++) {
        acc += hist[i];
        if (acc > total * 0.01) {
          lo = i;
          break;
        }
      }
      acc = 0;
      for (var i = 255; i >= 0; i--) {
        acc += hist[i];
        if (acc > total * 0.01) {
          hi = i;
          break;
        }
      }
      if (hi - lo >= 10) {
        final scale = 255.0 / (hi - lo);
        for (final p in image) {
          final v = ((p.r - lo) * scale).clamp(0, 255);
          p.r = v;
          p.g = v;
          p.b = v;
        }
      }

      image = img.convolution(image, filter: const [0, -0.5, 0, -0.5, 3, -0.5, 0, -0.5, 0]);
    }

    return Uint8List.fromList(img.encodeJpg(image, quality: 92));
  } catch (_) {
    return job.jpeg;
  }
}

/// Nitidezza di una foto: varianza del laplaciano sulla parte centrale (dove di solito
/// c'è il foglio). Più alta = più nitida. Serve a tenere lo scatto meno mosso di una raffica.
double photoSharpness(Uint8List jpeg) {
  try {
    final decoded = img.decodeJpg(jpeg);
    if (decoded == null) return 0;
    final g = img.grayscale(decoded);
    final x0 = g.width ~/ 5, x1 = g.width - g.width ~/ 5;
    final y0 = g.height ~/ 5, y1 = g.height - g.height ~/ 5;
    double sum = 0, sumSq = 0;
    var n = 0;
    for (var y = y0 + 1; y < y1 - 1; y++) {
      for (var x = x0 + 1; x < x1 - 1; x++) {
        final lap = 4 * g.getPixel(x, y).r -
            g.getPixel(x - 1, y).r -
            g.getPixel(x + 1, y).r -
            g.getPixel(x, y - 1).r -
            g.getPixel(x, y + 1).r;
        sum += lap;
        sumSq += lap * lap;
        n++;
      }
    }
    if (n == 0) return 0;
    final mean = sum / n;
    return sumSq / n - mean * mean;
  } catch (_) {
    return 0;
  }
}
