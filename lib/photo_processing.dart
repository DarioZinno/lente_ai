import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Parametri per [processPhoto] (passati a compute(), quindi in un solo oggetto).
class PhotoJob {
  final Uint8List jpeg;
  final int rotation; // gradi in più: 0, 90, 180, 270
  final bool enhance; // bianco e nero, contrasto e nitidezza per i documenti
  const PhotoJob(this.jpeg, {this.rotation = 0, this.enhance = false});
}

/// Gira la foto e, per i documenti, la prepara per la lettura da parte dell'AI.
/// Se qualcosa va storto restituisce la foto originale.
Uint8List processPhoto(PhotoJob job) {
  if (job.rotation % 360 == 0 && !job.enhance) return job.jpeg;
  try {
    var image = img.decodeJpg(job.jpeg);
    if (image == null) return job.jpeg;

    if (job.rotation % 360 != 0) {
      image = img.copyRotate(image, angle: job.rotation % 360);
    }
    if (job.enhance) image = enhanceDocument(image);

    return Uint8List.fromList(img.encodeJpg(image, quality: 90));
  } catch (_) {
    return job.jpeg;
  }
}

/// Elaborazione per i documenti:
/// 1. bianco e nero;
/// 2. correzione della luce: si stima il colore del foglio zona per zona (su una copia
///    ridotta, con un filtro di massimo che "cancella" le lettere e una sfocatura) e si
///    divide l'immagine per quello sfondo. Ombre della mano e luce non uniforme spariscono
///    e la carta diventa bianca ovunque;
/// 3. livelli: l'1% più scuro diventa nero, l'1% più chiaro bianco;
/// 4. gamma 1.5: i tratti grigi delle lettere diventano più scuri, la carta resta bianca;
/// 5. ingrandimento 2x (fino a circa 1440 px): i modelli AI leggono meglio il testo
///    piccolo se l'immagine ha più pixel (dedicano più "attenzione" a ogni zona);
/// 6. leggera nitidezza.
img.Image enhanceDocument(img.Image src) {
  final w = src.width, h = src.height;
  final n = w * h;

  // 1. luminanza 0..255
  final lum = Float32List(n);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final p = src.getPixel(x, y);
      lum[y * w + x] = (0.299 * p.r + 0.587 * p.g + 0.114 * p.b).toDouble();
    }
  }

  // 2. sfondo stimato su una copia 4 volte più piccola
  const f = 4;
  final sw = (w / f).ceil(), sh = (h / f).ceil();
  var small = Float32List(sw * sh);
  for (var sy = 0; sy < sh; sy++) {
    for (var sx = 0; sx < sw; sx++) {
      double sum = 0;
      var cnt = 0;
      for (var y = sy * f; y < (sy + 1) * f && y < h; y++) {
        for (var x = sx * f; x < (sx + 1) * f && x < w; x++) {
          sum += lum[y * w + x];
          cnt++;
        }
      }
      small[sy * sw + sx] = cnt == 0 ? 0.0 : sum / cnt;
    }
  }
  small = _maxFilter(small, sw, sh, 2); // 5x5: toglie le lettere scure
  small = _boxBlur(small, sw, sh, 3);
  small = _boxBlur(small, sw, sh, 3);

  final flat = Float32List(n);
  for (var y = 0; y < h; y++) {
    final fy = ((y + 0.5) / f - 0.5).clamp(0.0, sh - 1.0);
    final y0 = fy.floor(), y1 = (y0 + 1).clamp(0, sh - 1);
    final ty = fy - y0;
    for (var x = 0; x < w; x++) {
      final fx = ((x + 0.5) / f - 0.5).clamp(0.0, sw - 1.0);
      final x0 = fx.floor(), x1 = (x0 + 1).clamp(0, sw - 1);
      final tx = fx - x0;
      final bg = (small[y0 * sw + x0] * (1 - tx) + small[y0 * sw + x1] * tx) * (1 - ty) +
          (small[y1 * sw + x0] * (1 - tx) + small[y1 * sw + x1] * tx) * ty;
      flat[y * w + x] = (lum[y * w + x] / (bg < 1 ? 1 : bg)).clamp(0.0, 1.2).toDouble();
    }
  }

  // 3. percentili 1% e 99% (istogramma su 0..1.2)
  const bins = 1200;
  final hist = List<int>.filled(bins + 1, 0);
  for (var i = 0; i < n; i++) {
    hist[(flat[i] / 1.2 * bins).round().clamp(0, bins)]++;
  }
  var lo = 0, hi = bins, acc = 0;
  for (var i = 0; i <= bins; i++) {
    acc += hist[i];
    if (acc > n * 0.01) {
      lo = i;
      break;
    }
  }
  acc = 0;
  for (var i = bins; i >= 0; i--) {
    acc += hist[i];
    if (acc > n * 0.01) {
      hi = i;
      break;
    }
  }
  final loV = lo / bins * 1.2, hiV = hi / bins * 1.2;
  final range = (hiV - loV) < 0.02 ? 0.02 : (hiV - loV);

  // 4. gamma e immagine in scala di grigi
  var out = img.Image(width: w, height: h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final t = ((flat[y * w + x] - loV) / range).clamp(0.0, 1.0);
      final v = (math.pow(t, 1.5) * 255).round();
      out.setPixelRgb(x, y, v, v, v);
    }
  }

  // 5. ingrandimento 2x se la foto è piccola (720 -> 1440)
  if (w < 1000 && h < 1000) {
    out = img.copyResize(out, width: w * 2, height: h * 2, interpolation: img.Interpolation.cubic);
  }

  // 6. nitidezza leggera
  return img.convolution(out, filter: const [0, -0.4, 0, -0.4, 2.6, -0.4, 0, -0.4, 0]);
}

/// Massimo in una finestra (2r+1)x(2r+1), separabile.
Float32List _maxFilter(Float32List a, int w, int h, int r) {
  final tmp = Float32List(w * h), out = Float32List(w * h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      var m = a[y * w + x];
      for (var k = -r; k <= r; k++) {
        final xx = x + k;
        if (xx >= 0 && xx < w && a[y * w + xx] > m) m = a[y * w + xx];
      }
      tmp[y * w + x] = m;
    }
  }
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      var m = tmp[y * w + x];
      for (var k = -r; k <= r; k++) {
        final yy = y + k;
        if (yy >= 0 && yy < h && tmp[yy * w + x] > m) m = tmp[yy * w + x];
      }
      out[y * w + x] = m;
    }
  }
  return out;
}

/// Media in una finestra (2r+1)x(2r+1), separabile (due passate ≈ sfocatura gaussiana).
Float32List _boxBlur(Float32List a, int w, int h, int r) {
  final tmp = Float32List(w * h), out = Float32List(w * h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      double s = 0;
      var c = 0;
      for (var k = -r; k <= r; k++) {
        final xx = x + k;
        if (xx >= 0 && xx < w) {
          s += a[y * w + xx];
          c++;
        }
      }
      tmp[y * w + x] = s / c;
    }
  }
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      double s = 0;
      var c = 0;
      for (var k = -r; k <= r; k++) {
        final yy = y + k;
        if (yy >= 0 && yy < h) {
          s += tmp[yy * w + x];
          c++;
        }
      }
      out[y * w + x] = s / c;
    }
  }
  return out;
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
