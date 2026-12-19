import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Le foto degli occhiali arrivano come le legge il sensore, che sul Frame è montato
/// di lato: il mondo risulta girato di 90° in senso orario. L'SDK (RxPhoto con
/// upright: true) le raddrizza ruotandole di 270° in senso orario; lo facciamo noi qui,
/// una sola volta e senza ricomprimere il JPEG.
const int kSensorRotation = 270;

/// Gli scatti di un gesto: per ogni zona del sensore (pan) la raffica di foto, così
/// come arrivano dagli occhiali. Passato a compute(), quindi tutto in un oggetto.
class GlassesJob {
  final List<List<Uint8List>> zones;

  /// Rotazione totale in senso orario (kSensorRotation + correzione dell'utente).
  final int rotation;

  /// Documento: fusione della raffica, unione delle zone, bianco e nero.
  final bool document;

  /// Correzione della luce, contrasto, ingrandimento e nitidezza (solo per i documenti).
  final bool enhance;

  const GlassesJob(this.zones,
      {required this.rotation, required this.document, required this.enhance});
}

class GlassesResult {
  final List<Uint8List> images;

  /// Breve descrizione di cosa è stato fatto, per la scheda "Ultima foto".
  final String info;

  const GlassesResult(this.images, this.info);
}

/// Elabora gli scatti di un gesto. Non lancia eccezioni: se qualcosa va storto
/// restituisce lo scatto migliore di ogni zona così com'è.
GlassesResult processGlassesCapture(GlassesJob job) {
  final zones = [
    for (final z in job.zones)
      if (z.isNotEmpty) z
  ];
  if (zones.isEmpty) return const GlassesResult([], 'nessuna foto');
  try {
    return job.document ? _processDocument(zones, job) : _processPhoto(zones, job);
  } catch (e) {
    return GlassesResult([for (final z in zones) z.last], 'non elaborata ($e)');
  }
}

// ------------------------------------------------------------------ foto normali

GlassesResult _processPhoto(List<List<Uint8List>> zones, GlassesJob job) {
  final out = <Uint8List>[];
  for (final burst in zones) {
    img.Image? best;
    var bestScore = -1.0;
    for (final jpeg in burst) {
      final decoded = img.decodeJpg(jpeg);
      if (decoded == null) continue;
      final score = burst.length == 1 ? 0.0 : _sharpness(_lumaOf(decoded));
      if (best == null || score > bestScore) {
        best = decoded;
        bestScore = score;
      }
    }
    if (best == null) continue;
    final r = _normDegrees(job.rotation);
    final turned = r == 0 ? best : img.copyRotate(best, angle: r);
    out.add(Uint8List.fromList(img.encodeJpg(turned, quality: 92)));
  }
  return GlassesResult(out, 'foto a colori');
}

// --------------------------------------------------------------------- documenti

GlassesResult _processDocument(List<List<Uint8List>> zones, GlassesJob job) {
  // 1. ogni zona: decodifica e fusione degli scatti della raffica
  final planes = <_Plane>[];
  final used = <int>[];
  for (final burst in zones) {
    final frames = <_Plane>[];
    for (final jpeg in burst) {
      final decoded = img.decodeJpg(jpeg);
      if (decoded != null) frames.add(_destripe(_lumaOf(decoded)));
    }
    if (frames.isEmpty) continue;
    final (stacked, n) = _stack(frames);
    planes.add(stacked);
    used.add(n);
  }
  if (planes.isEmpty) return const GlassesResult([], 'foto illeggibili');

  // 2. due zone: si cerca dove si sovrappongono e si uniscono in una sola pagina
  var parts = planes;
  var joined = false;
  if (planes.length == 2 && planes[0].w == planes[1].w && planes[0].h == planes[1].h) {
    final offset = _zoneOffset(planes[0], planes[1]);
    if (offset != null) {
      final (dx, dy, _) = offset;
      parts = [_stitch(planes[0], planes[1], dx, dy)];
      joined = true;
    }
  }

  // 3. rotazione, miglioramento, JPEG
  final out = <Uint8List>[];
  for (final p in parts) {
    final upright = _rotate(p, job.rotation);
    final image = job.enhance ? _enhance(upright) : _toImage(upright);
    out.add(Uint8List.fromList(img.encodeJpg(image, quality: 92)));
  }

  final fused = used.map((n) => '$n').join('+');
  final info = StringBuffer();
  if (planes.length == 2) info.write(joined ? '2 zone unite' : '2 zone separate');
  if (used.any((n) => n > 1)) {
    if (info.isNotEmpty) info.write(' · ');
    info.write('scatti fusi $fused');
  }
  if (job.enhance) {
    if (info.isNotEmpty) info.write(' · ');
    info.write('migliorata');
  }
  return GlassesResult(out, info.toString());
}

// ------------------------------------------------------------ piano di luminanza

/// Immagine in scala di grigi come numeri 0..255 (calcoli più semplici e veloci).
class _Plane {
  final int w;
  final int h;
  final Float32List d;
  _Plane(this.w, this.h) : d = Float32List(w * h);
}

_Plane _lumaOf(img.Image im) {
  final p = _Plane(im.width, im.height);
  // l'iteratore riusa lo stesso oggetto Pixel: molto più veloce di getPixel(x, y)
  for (final px in im) {
    p.d[px.y * p.w + px.x] = (0.299 * px.r + 0.587 * px.g + 0.114 * px.b).toDouble();
  }
  return p;
}

/// Toglie il rumore "a righe" del sensore (più forte con poca luce e guadagno alto):
/// ogni riga ha un piccolo scostamento di luminosità, che dopo la rotazione diventa una
/// striscia verticale e che il miglioramento del contrasto renderebbe enorme.
/// La mediana di ogni riga (quasi sempre carta) si confronta con quella delle righe
/// vicine; la differenza, se piccola, si toglie. Le differenze grandi sono contenuto vero
/// (es. il bordo del foglio) e restano.
_Plane _destripe(_Plane p) {
  final w = p.w, h = p.h;
  if (w < 4 || h < 20) return p;
  final med = Float32List(h);
  final buf = Float32List((w + 1) ~/ 2);
  for (var y = 0; y < h; y++) {
    var n = 0;
    for (var x = 0; x < w; x += 2) {
      buf[n++] = p.d[y * w + x];
    }
    final row = Float32List.sublistView(buf, 0, n)..sort();
    med[y] = row[n ~/ 2];
  }
  const r = 8;
  for (var y = 0; y < h; y++) {
    double sum = 0;
    var c = 0;
    for (var k = -r; k <= r; k++) {
      final yy = y + k;
      if (yy >= 0 && yy < h) {
        sum += med[yy];
        c++;
      }
    }
    final off = (med[y] - sum / c).clamp(-15.0, 15.0).toDouble();
    if (off == 0) continue;
    final base = y * w;
    for (var x = 0; x < w; x++) {
      p.d[base + x] -= off;
    }
  }
  return p;
}

img.Image _toImage(_Plane p) {
  final out = img.Image(width: p.w, height: p.h);
  for (var y = 0; y < p.h; y++) {
    for (var x = 0; x < p.w; x++) {
      final v = p.d[y * p.w + x].round().clamp(0, 255).toInt();
      out.setPixelRgb(x, y, v, v, v);
    }
  }
  return out;
}

int _normDegrees(int degrees) => ((degrees % 360) + 360) % 360;

/// Rotazione di 0/90/180/270 gradi in senso orario.
_Plane _rotate(_Plane p, int degrees) {
  final r = _normDegrees(degrees);
  if (r == 0) return p;
  if (r == 180) {
    final o = _Plane(p.w, p.h);
    final n = p.d.length;
    for (var i = 0; i < n; i++) {
      o.d[i] = p.d[n - 1 - i];
    }
    return o;
  }
  final o = _Plane(p.h, p.w);
  for (var y = 0; y < p.h; y++) {
    for (var x = 0; x < p.w; x++) {
      final v = p.d[y * p.w + x];
      if (r == 90) {
        // senso orario: (x, y) -> (h - 1 - y, x)
        o.d[x * o.w + (p.h - 1 - y)] = v;
      } else {
        // 270 in senso orario (= 90 antiorario): (x, y) -> (y, w - 1 - x)
        o.d[(p.w - 1 - x) * o.w + y] = v;
      }
    }
  }
  return o;
}

/// Media su blocchi f x f.
_Plane _down(_Plane p, int f) {
  final sw = p.w ~/ f, sh = p.h ~/ f;
  final o = _Plane(sw, sh);
  final div = (f * f).toDouble();
  for (var y = 0; y < sh; y++) {
    for (var x = 0; x < sw; x++) {
      double s = 0;
      for (var yy = 0; yy < f; yy++) {
        final r = (y * f + yy) * p.w + x * f;
        for (var xx = 0; xx < f; xx++) {
          s += p.d[r + xx];
        }
      }
      o.d[y * sw + x] = s / div;
    }
  }
  return o;
}

/// Nitidezza: varianza del laplaciano nella parte centrale. Più alta = meno mossa.
double _sharpness(_Plane p) {
  final x0 = p.w ~/ 5, x1 = p.w - p.w ~/ 5;
  final y0 = p.h ~/ 5, y1 = p.h - p.h ~/ 5;
  double sum = 0, sumSq = 0;
  var n = 0;
  for (var y = y0 + 1; y < y1 - 1; y++) {
    final row = y * p.w;
    for (var x = x0 + 1; x < x1 - 1; x++) {
      final i = row + x;
      final lap = 4 * p.d[i] - p.d[i - 1] - p.d[i + 1] - p.d[i - p.w] - p.d[i + p.w];
      sum += lap;
      sumSq += lap * lap;
      n++;
    }
  }
  if (n == 0) return 0;
  final mean = sum / n;
  return sumSq / n - mean * mean;
}

// ------------------------------------------------------- fusione della raffica

/// Differenza media assoluta tra [ref] e [im] spostata: im(x + dx, y + dy) ≈ ref(x, y).
double _madShift(_Plane ref, _Plane im, int dx, int dy) {
  final w = ref.w, h = ref.h;
  final x0 = math.max(0, -dx), x1 = math.min(w, w - dx);
  final y0 = math.max(0, -dy), y1 = math.min(h, h - dy);
  if (x1 - x0 < w ~/ 2 || y1 - y0 < h ~/ 2) return double.infinity;
  double s = 0;
  var n = 0;
  for (var y = y0; y < y1; y += 2) {
    final rr = y * w, ri = (y + dy) * w + dx;
    for (var x = x0; x < x1; x += 2) {
      s += (ref.d[rr + x] - im.d[ri + x]).abs();
      n++;
    }
  }
  return n == 0 ? double.infinity : s / n;
}

/// Spostamento intero di [im] rispetto a [ref]: prima su copie ridotte di 4 (±48 px: la
/// testa si sposta un po' tra uno scatto e l'altro), poi ±3 px a piena risoluzione.
/// Restituisce (dx, dy, differenza media).
(int, int, double) _align(_Plane ref, _Plane im) {
  final rs = _down(ref, 4), ims = _down(im, 4);
  var best = double.infinity;
  var bx = 0, by = 0;
  for (var dy = -12; dy <= 12; dy++) {
    for (var dx = -12; dx <= 12; dx++) {
      final s = _madShift(rs, ims, dx, dy);
      if (s < best) {
        best = s;
        bx = dx;
        by = dy;
      }
    }
  }
  final cx = bx * 4, cy = by * 4;
  var fx = cx, fy = cy;
  best = double.infinity;
  for (var dy = cy - 3; dy <= cy + 3; dy++) {
    for (var dx = cx - 3; dx <= cx + 3; dx++) {
      final s = _madShift(ref, im, dx, dy);
      if (s < best) {
        best = s;
        fx = dx;
        fy = dy;
      }
    }
  }
  return (fx, fy, best);
}

/// Fonde gli scatti di una raffica: riferimento = il più nitido; gli altri, se non sono
/// mossi (nitidezza almeno 75% del migliore) e si allineano bene, vengono riallineati e
/// mediati. Meno rumore e meno blocchetti della compressione JPEG.
/// Restituisce (immagine, quanti scatti sono stati usati).
(_Plane, int) _stack(List<_Plane> frames) {
  if (frames.length == 1) return (frames.first, 1);
  final sharp = [for (final f in frames) _sharpness(f)];
  var ri = 0;
  for (var i = 1; i < sharp.length; i++) {
    if (sharp[i] > sharp[ri]) ri = i;
  }
  final ref = frames[ri];
  final w = ref.w, h = ref.h;
  final acc = Float32List.fromList(ref.d);
  final cnt = Float32List(w * h)..fillRange(0, w * h, 1.0);
  var used = 1;
  for (var i = 0; i < frames.length; i++) {
    if (i == ri || sharp[i] < 0.75 * sharp[ri]) continue;
    final f = frames[i];
    if (f.w != w || f.h != h) continue;
    final (dx, dy, err) = _align(ref, f);
    if (err > 12 || dx.abs() > 48 || dy.abs() > 48) continue;
    final x0 = math.max(0, -dx), x1 = math.min(w, w - dx);
    final y0 = math.max(0, -dy), y1 = math.min(h, h - dy);
    for (var y = y0; y < y1; y++) {
      final rr = y * w, rf = (y + dy) * w + dx;
      for (var x = x0; x < x1; x++) {
        acc[rr + x] += f.d[rf + x];
        cnt[rr + x] += 1;
      }
    }
    used++;
  }
  if (used == 1) return (ref, 1);
  final out = _Plane(w, h);
  for (var i = 0; i < w * h; i++) {
    out.d[i] = acc[i] / cnt[i];
  }
  return (out, used);
}

// ------------------------------------------------------------ unione delle zone

/// Correlazione normalizzata tra due rettangoli; -1 se uno dei due è quasi uniforme
/// (carta bianca: non c'è niente da confrontare).
double _zncc(_Plane a, int ax0, int ay0, _Plane b, int bx0, int by0, int w, int h) {
  double sa = 0, sb = 0, saa = 0, sbb = 0, sab = 0;
  var n = 0;
  for (var y = 0; y < h; y++) {
    final ra = (ay0 + y) * a.w + ax0, rb = (by0 + y) * b.w + bx0;
    for (var x = 0; x < w; x++) {
      final va = a.d[ra + x], vb = b.d[rb + x];
      sa += va;
      sb += vb;
      saa += va * va;
      sbb += vb * vb;
      sab += va * vb;
      n++;
    }
  }
  if (n < 50) return -1;
  final ma = sa / n, mb = sb / n;
  final varA = saa / n - ma * ma, varB = sbb / n - mb * mb;
  if (varA < 16 || varB < 16) return -1;
  return (sab / n - ma * mb) / math.sqrt(varA * varB);
}

/// Le due zone (pan -140 e +140) sono la stessa scena spostata di 560 px lungo x
/// (verso ignoto) più il movimento della testa tra i due scatti (fino a ±40 px).
/// Restituisce (dx, dy, correlazione) con b(x - dx, y - dy) ≈ a(x, y), oppure null
/// se la sovrapposizione non è affidabile (in quel caso le zone restano separate).
(int, int, double)? _zoneOffset(_Plane a, _Plane b) {
  const nominal = 560;
  final ah = _down(a, 2), bh = _down(b, 2);
  final w = ah.w, h = ah.h;
  var best = -2.0;
  var bx = 0, by = 0;
  for (final sign in const [1, -1]) {
    for (var ddx = -20; ddx <= 20; ddx++) {
      final dx = sign * (nominal ~/ 2) + ddx;
      for (var dy = -20; dy <= 20; dy++) {
        final x0 = math.max(0, dx), x1 = math.min(w, w + dx);
        final y0 = math.max(0, dy), y1 = math.min(h, h + dy);
        if (x1 - x0 < 30 || y1 - y0 < h ~/ 2) continue;
        final s = _zncc(ah, x0, y0, bh, x0 - dx, y0 - dy, x1 - x0, y1 - y0);
        if (s > best) {
          best = s;
          bx = dx;
          by = dy;
        }
      }
    }
  }
  // sotto 0.6 la corrispondenza non è sicura (es. righe di testo simili): zone separate
  if (best < 0.6) return null;

  final cx = bx * 2, cy = by * 2;
  var fx = cx, fy = cy;
  best = -2.0;
  for (var dx = cx - 2; dx <= cx + 2; dx++) {
    for (var dy = cy - 2; dy <= cy + 2; dy++) {
      final x0 = math.max(0, dx), x1 = math.min(a.w, a.w + dx);
      final y0 = math.max(0, dy), y1 = math.min(a.h, a.h + dy);
      if (x1 - x0 < 60 || y1 - y0 < a.h ~/ 2) continue;
      final s = _zncc(a, x0, y0, b, x0 - dx, y0 - dy, x1 - x0, y1 - y0);
      if (s > best) {
        best = s;
        fx = dx;
        fy = dy;
      }
    }
  }
  if (best < 0.6) return null;
  return (fx, fy, best);
}

/// Unisce le due zone: tela larga w + |dx| con le righe comuni alle due (si perdono |dy|
/// righe). Nella sovrapposizione le due foto sfumano l'una nell'altra.
_Plane _stitch(_Plane a, _Plane b, int dx, int dy) {
  final w = a.w, h = a.h;
  final outW = w + dx.abs(), outH = h - dy.abs();
  final ax = dx >= 0 ? 0 : -dx, bx = ax + dx;
  final ay = math.max(0, dy), by = math.max(0, -dy);
  final out = _Plane(outW, outH);
  final wsum = Float32List(outW * outH);
  final ramp = Float32List(w);
  for (var x = 0; x < w; x++) {
    ramp[x] = (math.min(x + 1, w - x) / 40.0).clamp(0.0, 1.0).toDouble();
  }
  void put(_Plane p, int ox, int oy) {
    for (var y = 0; y < outH; y++) {
      final rs = (oy + y) * w, ro = y * outW + ox;
      for (var x = 0; x < w; x++) {
        out.d[ro + x] += p.d[rs + x] * ramp[x];
        wsum[ro + x] += ramp[x];
      }
    }
  }

  put(a, ax, ay);
  put(b, bx, by);
  for (var i = 0; i < out.d.length; i++) {
    out.d[i] = wsum[i] > 0 ? out.d[i] / wsum[i] : 255.0;
  }
  return out;
}

// ------------------------------------------------------ miglioramento documenti

/// 1. correzione della luce: il colore del foglio viene stimato zona per zona (copia
///    ridotta, filtro di massimo che "cancella" le lettere, sfocatura) e diviso via:
///    ombre e luce non uniforme spariscono e la carta diventa bianca ovunque;
/// 2. livelli: l'1% più scuro diventa nero, l'1% più chiaro bianco;
/// 3. gamma 1.5: le lettere grigie diventano più scure, la carta resta bianca;
/// 4. ingrandimento fino a 2x (lato lungo al massimo 2560 px, il limite oltre il quale
///    Claude e Gemini rimpiccioliscono le immagini): i modelli leggono meglio il testo piccolo;
/// 5. leggera nitidezza.
img.Image _enhance(_Plane src) {
  final w = src.w, h = src.h;
  final n = w * h;
  final lum = src.d;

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
  small = _maxFilter(small, sw, sh, 2);
  small = _boxBlur(small, sw, sh, 3);
  small = _boxBlur(small, sw, sh, 3);

  final flat = Float32List(n);
  for (var y = 0; y < h; y++) {
    final fy = ((y + 0.5) / f - 0.5).clamp(0.0, sh - 1.0).toDouble();
    final y0 = fy.floor(), y1 = math.min(y0 + 1, sh - 1);
    final ty = fy - y0;
    for (var x = 0; x < w; x++) {
      final fx = ((x + 0.5) / f - 0.5).clamp(0.0, sw - 1.0).toDouble();
      final x0 = fx.floor(), x1 = math.min(x0 + 1, sw - 1);
      final tx = fx - x0;
      final bg = (small[y0 * sw + x0] * (1 - tx) + small[y0 * sw + x1] * tx) * (1 - ty) +
          (small[y1 * sw + x0] * (1 - tx) + small[y1 * sw + x1] * tx) * ty;
      flat[y * w + x] = (lum[y * w + x] / (bg < 1 ? 1 : bg)).clamp(0.0, 1.2).toDouble();
    }
  }

  const bins = 1200;
  final hist = List<int>.filled(bins + 1, 0);
  for (var i = 0; i < n; i++) {
    hist[(flat[i] / 1.2 * bins).round().clamp(0, bins).toInt()]++;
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

  var out = img.Image(width: w, height: h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final t = ((flat[y * w + x] - loV) / range).clamp(0.0, 1.0).toDouble();
      final v = (math.pow(t, 1.5) * 255).round();
      out.setPixelRgb(x, y, v, v, v);
    }
  }

  final scale = math.min(2.0, 2560 / math.max(w, h));
  if (scale > 1.05) {
    out = img.copyResize(out,
        width: (w * scale).round(),
        height: (h * scale).round(),
        interpolation: img.Interpolation.cubic);
  }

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
