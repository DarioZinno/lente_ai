import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';

import 'lens_renderer.dart';
import 'llm_client.dart';
import 'photo_processing.dart';
import 'settings.dart';

final _log = Logger('LensController');

/// Quello che il controller chiede agli occhiali (veri o simulati).
abstract class LensIO {
  bool get glassesReady;
  /// Una o più foto (pagina intera = parte alta e parte bassa del sensore).
  Future<List<Uint8List>> capturePhotos();
  Future<void> showPage(LensPage page);
  Future<void> setDisplayOn(bool on);
  Future<void> clearDisplay();
}

enum LensMode { idle, cart, waiting, reading }

/// La macchina a stati dei gesti:
///
/// | Stato    | 1 tap             | 2 tap             | 3 tap                  |
/// |----------|-------------------|-------------------|------------------------|
/// | Riposo   | -                 | scatta (carrello) | riapri ultima risposta |
/// | Carrello | invia all'LLM     | aggiungi foto     | scarta l'ultima        |
/// | Attesa   | -                 | annulla           | -                      |
/// | Lettura  | blocco successivo | chiudi            | -                      |
///
/// In lettura il display si spegne dopo N secondi; il tap successivo
/// lo riaccende sullo stesso blocco.
class LensController extends ChangeNotifier {
  final LensIO io;
  final AppSettings settings;

  LensController({required this.io, required this.settings});

  LensMode mode = LensMode.idle;
  final List<Uint8List> cart = [];
  List<List<String>> pages = [];
  int pageIndex = 0;
  String lastAnswer = '';
  String? lastError;
  ui.Image? preview;

  /// Ultima foto ricevuta (dagli occhiali o dal telefono), per controllarla nell'app.
  Uint8List? lastPhoto;
  String lastPhotoInfo = '';
  bool displayOn = false;

  bool _busy = false;
  int _requestId = 0;
  Timer? _sleepTimer;

  LensRenderer get _renderer => LensRenderer(
        fontSize: settings.fontSize,
        lineSpacing: settings.lineSpacing,
        width: settings.areaWidth,
        height: settings.areaHeight,
      );

  String get modeLabel {
    switch (mode) {
      case LensMode.idle:
        return 'Riposo';
      case LensMode.cart:
        return 'Carrello: ${cart.length} foto';
      case LensMode.waiting:
        return 'In attesa della risposta…';
      case LensMode.reading:
        return 'Lettura: blocco ${pageIndex + 1} di ${pages.length}';
    }
  }

  // ---------------------------------------------------------------- gesti

  /// Ultimo gesto ricevuto, mostrato nell'app: serve a capire se gli occhiali sentono i tap.
  String lastTapInfo = 'nessun tap ricevuto';

  Future<void> onTaps(int taps) async {
    _log.fine('taps: $taps in $mode');
    final t = DateTime.now();
    lastTapInfo = 'ultimo gesto: $taps tap alle '
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}'
        '${_busy ? ' (ignorato: occupato)' : ''}';
    notifyListeners();
    if (_busy) return; // sta già inviando qualcosa agli occhiali

    // risveglio: in lettura col display spento, qualsiasi tap riaccende lo stesso blocco
    if (mode == LensMode.reading && !displayOn) {
      await _showCurrentPage();
      return;
    }

    switch (mode) {
      case LensMode.idle:
        if (taps == 2) {
          await _capture();
        } else if (taps >= 3 && pages.isNotEmpty) {
          mode = LensMode.reading;
          await _showCurrentPage();
        }
      case LensMode.cart:
        if (taps == 1) {
          unawaited(_send());
        } else if (taps == 2) {
          await _capture();
        } else if (taps >= 3) {
          await _removeLast();
        }
      case LensMode.waiting:
        if (taps == 2) await _cancelRequest();
      case LensMode.reading:
        if (taps == 1) {
          await _next();
        } else if (taps >= 2) {
          await _close();
        }
    }
  }

  // --------------------------------------------------------------- azioni

  Future<void> _capture() async {
    if (!io.glassesReady) {
      lastError = 'Occhiali non collegati: usa "Foto dal telefono".';
      notifyListeners();
      return;
    }
    _busy = true;
    try {
      final sw = Stopwatch()..start();
      final photos = await io.capturePhotos();
      sw.stop();
      if (photos.isEmpty) lastError = 'Nessuna foto ricevuta dagli occhiali.';
      for (final photo in photos) {
        await addPhoto(photo, fromGlasses: true, took: sw.elapsed);
      }
    } catch (e) {
      lastError = 'Scatto non riuscito: $e';
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// Aggiunge una foto al carrello (dagli occhiali o dal telefono).
  Future<void> addPhoto(Uint8List original, {bool fromGlasses = false, Duration? took}) async {
    var jpeg = original;
    final improve = fromGlasses && settings.enhancePhotos;
    if (fromGlasses && (improve || settings.photoRotation % 360 != 0)) {
      // fuori dal thread dell'interfaccia: decodifica e filtri richiedono un attimo
      jpeg = await compute(
          processPhoto, PhotoJob(original, rotation: settings.photoRotation, enhance: improve));
    }
    lastPhoto = jpeg;
    final t = DateTime.now();
    final hhmm = '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';
    lastPhotoInfo = '${(jpeg.length / 1024).toStringAsFixed(0)} KB · '
        '${fromGlasses ? 'occhiali' : 'telefono'}'
        '${took != null ? ' · ${(took.inMilliseconds / 1000).toStringAsFixed(1)} s' : ''}'
        '${improve ? ' · migliorata' : ''}'
        ' · $hhmm';
    cart.add(jpeg);
    mode = LensMode.cart;
    lastError = null;
    notifyListeners();
    await _showLabel('FOTO ${cart.length}');
  }

  Future<void> _removeLast() async {
    if (cart.isNotEmpty) cart.removeLast();
    if (cart.isEmpty) {
      mode = LensMode.idle;
      await _displayOff();
    } else {
      await _showLabel('FOTO ${cart.length}');
    }
    notifyListeners();
  }

  /// Invia il carrello all'LLM (pubblico: c'è anche un pulsante nell'app).
  Future<void> sendCart() => _send();

  Future<void> _send() async {
    if (cart.isEmpty) return;
    final id = ++_requestId;
    final photos = List<Uint8List>.from(cart);
    cart.clear();
    mode = LensMode.waiting;
    lastError = null;
    notifyListeners();
    await _showLabel('...');

    String text;
    try {
      text = await LlmClient.ask(settings: settings, prompt: settings.prompt, images: photos);
    } catch (e) {
      text = 'Errore: $e';
      lastError = text;
    }
    if (id != _requestId) return; // annullata nel frattempo

    lastAnswer = text;
    pages = _renderer.paginate(text);
    pageIndex = 0;
    mode = LensMode.reading;
    notifyListeners();
    await _showCurrentPage();
  }

  Future<void> _cancelRequest() async {
    _requestId++;
    mode = LensMode.idle;
    notifyListeners();
    await _displayOff();
  }

  Future<void> _next() async {
    if (pageIndex < pages.length - 1) {
      pageIndex++;
      await _showCurrentPage();
    } else {
      await _close();
    }
  }

  Future<void> _close() async {
    mode = LensMode.idle;
    notifyListeners();
    await _displayOff();
  }

  /// Ricalcola i blocchi dopo un cambio di impostazioni (dimensione, area…).
  Future<void> refreshLayout() async {
    if (lastAnswer.isEmpty) return;
    pages = _renderer.paginate(lastAnswer);
    pageIndex = pageIndex.clamp(0, pages.length - 1).toInt();
    notifyListeners();
    if (mode == LensMode.reading && displayOn) await _showCurrentPage();
  }

  // ------------------------------------------------------------- display

  Future<void> _showCurrentPage() async {
    if (pages.isEmpty) return;
    final footer = pages.length > 1 ? '${pageIndex + 1}/${pages.length}' : null;
    final page = await _renderer.renderPage(pages[pageIndex], footer: footer);
    await _push(page);
    _armSleepTimer();
  }

  Future<void> _showLabel(String text) async {
    final page = await _renderer.renderLabel(text);
    await _push(page);
    _armSleepTimer();
  }

  Future<void> _push(LensPage page) async {
    preview = page.preview;
    displayOn = true;
    notifyListeners();
    if (!io.glassesReady) return; // modalità simulatore: solo anteprima
    _busy = true;
    try {
      await io.setDisplayOn(true);
      await io.showPage(page);
    } catch (e) {
      lastError = 'Invio al display non riuscito: $e';
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  void _armSleepTimer() {
    _sleepTimer?.cancel();
    if (settings.sleepSeconds <= 0) return;
    _sleepTimer = Timer(Duration(seconds: settings.sleepSeconds), () {
      if (mode != LensMode.waiting) _displayOff();
    });
  }

  Future<void> _displayOff() async {
    _sleepTimer?.cancel();
    displayOn = false;
    notifyListeners();
    if (!io.glassesReady) return;
    try {
      await io.clearDisplay();
      await io.setDisplayOn(false);
    } catch (e) {
      _log.warning('spegnimento display: $e');
    }
  }

  @override
  void dispose() {
    _sleepTimer?.cancel();
    super.dispose();
  }
}
