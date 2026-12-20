import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';

import 'archive.dart';
import 'lens_renderer.dart';
import 'llm_client.dart';
import 'pdf_library.dart';
import 'photo_processing.dart';
import 'settings.dart';

final _log = Logger('LensController');

/// Quello che il controller chiede agli occhiali (veri o simulati).
abstract class LensIO {
  bool get glassesReady;

  /// Gli scatti di un gesto: per ogni zona del sensore la raffica di foto, così come
  /// arrivano dagli occhiali (non ancora ruotate né elaborate).
  Future<List<List<Uint8List>>> captureZones();

  /// Esposizione usata dagli occhiali per l'ultimo scatto (vuota se non nota).
  String get exposureInfo;
  Future<void> showPage(LensPage page);
  Future<void> setDisplayOn(bool on);
  Future<void> clearDisplay();
}

enum LensMode { idle, cart, waiting, reading }

/// La macchina a stati dei gesti. Con "gesti semplici" (predefinito) scattare richiede
/// un solo tap, che è il gesto più affidabile sul Frame:
///
/// | Stato    | 1 tap             | 2 tap             | 3 tap                  |
/// |----------|-------------------|-------------------|------------------------|
/// | Riposo   | scatta            | scatta            | riapri ultima risposta |
/// | Carrello | altra foto        | invia all'LLM     | scarta l'ultima        |
/// | Attesa   | -                 | annulla           | -                      |
/// | Lettura  | blocco successivo | chiudi            | torna al primo blocco  |
///
/// Gesti classici: a riposo scatta solo il doppio tap; nel carrello 1 tap invia e
/// 2 tap aggiungono una foto.
///
/// La risposta resta sulla lente finché non la chiudi con 2 tap (sull'ultimo blocco
/// 1 tap non fa niente). Solo se nelle impostazioni c'è uno spegnimento automatico, il
/// display si spegne e il tap successivo lo riaccende sullo stesso blocco.
class LensController extends ChangeNotifier {
  final LensIO io;
  final AppSettings settings;

  /// Archivio delle foto e libreria dei PDF: stanno nel telefono.
  final PhotoArchive archive;
  final PdfLibrary pdfs;

  LensController({
    required this.io,
    required this.settings,
    required this.archive,
    required this.pdfs,
  });

  LensMode mode = LensMode.idle;
  final List<Uint8List> cart = [];

  /// Per ogni foto del carrello, il suo id nell'archivio (null se non salvata).
  final List<String?> _cartIds = [];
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

  /// Cosa fanno i gesti nello stato attuale (mostrato nell'app).
  String get gestureHelp {
    final simple = settings.simpleTaps;
    switch (mode) {
      case LensMode.idle:
        return simple
            ? '1 tap: scatta · 3 tap: riapri l\'ultima risposta'
            : '2 tap: scatta · 3 tap: riapri l\'ultima risposta';
      case LensMode.cart:
        return simple
            ? '1 tap: altra foto · 2 tap: invia · 3 tap: togli l\'ultima'
            : '1 tap: invia · 2 tap: altra foto · 3 tap: togli l\'ultima';
      case LensMode.waiting:
        return '2 tap: annulla';
      case LensMode.reading:
        return '1 tap: avanti · 2 tap: chiudi · 3 tap: dall\'inizio';
    }
  }

  // ---------------------------------------------------------------- gesti

  /// Ultimo gesto ricevuto, mostrato nell'app: serve a capire se gli occhiali sentono i tap.
  String lastTapInfo = 'nessun tap ricevuto';

  static String _clock(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';

  /// Segnala nell'app un comando ricevuto ma non usato (es. un tasto del telecomando
  /// non previsto), così si capisce cosa manda il dispositivo.
  void noteInput(String text) {
    lastTapInfo = '$text alle ${_clock(DateTime.now())}';
    notifyListeners();
  }

  Future<void> onTaps(int taps, {String source = 'occhiali'}) async {
    _log.fine('taps: $taps in $mode');
    lastTapInfo = 'ultimo gesto: $taps tap ($source) alle ${_clock(DateTime.now())}'
        '${_busy ? ' (ignorato: occupato)' : ''}';
    notifyListeners();
    if (_busy) return; // sta già inviando qualcosa agli occhiali
    final simple = settings.simpleTaps;

    // risveglio: in lettura col display spento, qualsiasi tap riaccende lo stesso blocco
    if (mode == LensMode.reading && !displayOn) {
      await _showCurrentPage();
      return;
    }

    switch (mode) {
      case LensMode.idle:
        if (taps == 2 || (simple && taps == 1)) {
          await _capture();
        } else if (taps >= 3 && pages.isNotEmpty) {
          // riapre l'ultima risposta dall'inizio
          mode = LensMode.reading;
          pageIndex = 0;
          await _showCurrentPage();
        }
      case LensMode.cart:
        if (taps >= 3) {
          await _removeLast();
        } else if ((simple && taps == 2) || (!simple && taps == 1)) {
          unawaited(_send());
        } else {
          await _capture();
        }
      case LensMode.waiting:
        if (taps == 2) await _cancelRequest();
      case LensMode.reading:
        if (taps == 1) {
          await _next();
        } else if (taps == 2) {
          await _close();
        } else if (taps >= 3) {
          pageIndex = 0;
          await _showCurrentPage();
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
      final zones = await io.captureZones();
      final shots = zones.fold<int>(0, (n, z) => n + z.length);
      if (shots == 0) {
        lastError = 'Nessuna foto ricevuta dagli occhiali.';
        return;
      }
      // fuori dal thread dell'interfaccia: fusione, unione e filtri richiedono un attimo
      final result = await compute(
        processGlassesCapture,
        GlassesJob(
          zones,
          rotation: kSensorRotation + settings.photoRotation,
          document: settings.documentMode,
          enhance: settings.enhancePhotos,
        ),
      );
      sw.stop();
      if (result.images.isEmpty) {
        lastError = 'Foto non leggibili: riprova.';
        return;
      }
      for (final jpeg in result.images) {
        await _addToCart(jpeg, 'occhiali',
            '$shots scatti · ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)} s'
            '${result.info.isNotEmpty ? ' · ${result.info}' : ''}'
            '${io.exposureInfo.isNotEmpty ? '\n${io.exposureInfo}' : ''}');
      }
      await _showLabel('FOTO ${cart.length}');
    } catch (e) {
      lastError = 'Scatto non riuscito: $e';
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// Aggiunge al carrello una foto fatta col telefono o presa dalla galleria, oppure una
  /// foto dell'archivio ([archiveId]: non viene salvata una seconda volta).
  Future<void> addPhoto(Uint8List jpeg, {String? archiveId}) async {
    await _addToCart(jpeg, archiveId != null ? 'archivio' : 'telefono', '', archiveId: archiveId);
    notifyListeners();
    await _showLabel('FOTO ${cart.length}');
  }

  /// Mette la foto nel carrello e la salva nell'archivio del telefono.
  Future<void> _addToCart(Uint8List jpeg, String source, String info, {String? archiveId}) async {
    lastPhoto = jpeg;
    lastPhotoInfo = '${(jpeg.length / 1024).toStringAsFixed(0)} KB · $source'
        '${info.isNotEmpty && !info.startsWith('\n') ? ' · ' : ''}$info · ${_clock(DateTime.now())}';
    cart.add(jpeg);
    _cartIds.add(archiveId);
    mode = LensMode.cart;
    lastError = null;
    if (archiveId == null) {
      final index = _cartIds.length - 1;
      final id = await archive.add(jpeg, source: source, info: info);
      // il carrello potrebbe essere cambiato nel frattempo (invio o foto tolta)
      if (index < _cartIds.length && identical(cart[index], jpeg)) _cartIds[index] = id;
    }
  }

  Future<void> _removeLast() async {
    if (cart.isNotEmpty) {
      cart.removeLast();
      _cartIds.removeLast();
    }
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
    final ids = _cartIds.whereType<String>().toList();
    cart.clear();
    _cartIds.clear();
    final prompt = settings.prompt;
    mode = LensMode.waiting;
    lastError = null;
    notifyListeners();
    await _showLabel('...');

    String text;
    var ok = false;
    try {
      text = await LlmClient.ask(settings: settings, prompt: prompt, images: photos, library: pdfs);
      ok = true;
    } catch (e) {
      text = 'Errore: $e';
      lastError = text;
    }
    if (id != _requestId) return; // annullata nel frattempo
    // domanda e risposta restano nell'archivio, insieme alle foto
    if (ok) unawaited(archive.addAnswer(ids, prompt, text));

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

  /// Blocco successivo; sull'ultimo resta lì (si chiude con 2 tap).
  Future<void> _next() async {
    if (pageIndex >= pages.length - 1) return;
    pageIndex++;
    await _showCurrentPage();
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
    // la risposta resta finché non la chiudi, salvo spegnimento automatico impostato
    _armSleepTimer(settings.sleepSeconds);
  }

  Future<void> _showLabel(String text) async {
    final page = await _renderer.renderLabel(text);
    await _push(page);
    // le scritte brevi ("FOTO 2") si spengono da sole per risparmiare batteria
    _armSleepTimer(mode == LensMode.cart ? 20 : 0);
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

  void _armSleepTimer(int seconds) {
    _sleepTimer?.cancel();
    if (seconds <= 0) return;
    final forMode = mode;
    _sleepTimer = Timer(Duration(seconds: seconds), () {
      // solo se nel frattempo non è cambiato niente (es. è arrivata la risposta)
      if (mode == forMode && mode != LensMode.waiting) _displayOff();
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
