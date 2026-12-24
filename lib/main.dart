import 'dart:async';
import 'dart:typed_data';

import 'package:brilliant_ble/brilliant_device.dart';
import 'package:brilliant_ble/brilliant_scanned_device.dart';
import 'package:brilliant_msg/rx/click.dart';
import 'package:brilliant_msg/rx/tap.dart';
import 'package:brilliant_msg/tx/code.dart';
import 'package:brilliant_msg/tx/image_sprite_block.dart';
import 'package:brilliant_msg/tx/sprite.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:logging/logging.dart';
import 'package:simple_brilliant_app/brilliant_vision_app.dart';
import 'package:simple_brilliant_app/simple_brilliant_app.dart';

import 'archive.dart';
import 'archive_page.dart';
import 'firmware_updater.dart';
import 'lens_controller.dart';
import 'pdf_library.dart';
import 'pdf_page.dart';
import 'lens_renderer.dart';
import 'settings.dart';
import 'settings_page.dart';

// Codici dei messaggi verso gli occhiali (devono coincidere con assets/frame_app.lua)
const int msgTapSubs = 0x10;
const int msgClickSubs = 0x11;
const int msgClear = 0x12;
const int msgBrightness = 0x13;
const int msgDisplayPower = 0x14;
const int msgPosition = 0x15;
const int msgImageBlock = 0x20;

final _log = Logger('Main');

void main() {
  Logger.root.level = Level.INFO;
  Logger.root.onRecord.listen((r) => debugPrint('${r.level.name}: ${r.loggerName}: ${r.message}'));
  runApp(const LenteApp());
}

class LenteApp extends StatelessWidget {
  const LenteApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Lente AI',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        colorSchemeSeed: Colors.teal,
        useMaterial3: true,
      ),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => HomePageState();
}

/// SimpleFrameAppState gestisce connessione e caricamento dello script Lua,
/// BrilliantVisionAppState aggiunge lo scatto delle foto e le impostazioni della fotocamera.
class HomePageState extends State<HomePage>
    with SimpleFrameAppState, BrilliantVisionAppState
    implements LensIO {
  final AppSettings settings = AppSettings();
  final PhotoArchive archive = PhotoArchive();
  final PdfLibrary pdfs = PdfLibrary();
  late final LensController lens =
      LensController(io: this, settings: settings, archive: archive, pdfs: pdfs);

  StreamSubscription<int>? _tapSub;
  StreamSubscription<List<int>>? _aeSub;

  /// Messaggio degli occhiali con l'esposizione usata per lo scatto (vedi frame_app.lua).
  static const int msgAeInfo = 0x1E;
  String _exposureInfo = '';

  @override
  String get exposureInfo => _exposureInfo;

  /// "shutter limite guadagno limite errore luce" -> testo leggibile.
  void _onAeInfo(List<int> data) {
    try {
      final v = String.fromCharCodes(data.sublist(1)).trim().split(' ').map(double.parse).toList();
      if (v.length < 6) return;
      // una riga del sensore dura circa 41,6 µs; guadagno 16 = 1x
      String ms(double lines) => (lines * 0.0416).toStringAsFixed(0);
      String gx(double g) => (g / 16).toStringAsFixed(1);
      final dark = v[4] > 1.15 && v[0] >= v[1] - 1 && v[2] >= v[3] - 1;
      _exposureInfo = 'luce: tempo ${ms(v[0])} ms (max ${ms(v[1])}) · guadagno ${gx(v[2])}x '
          '(max ${gx(v[3])}x) · misurata ${v[5].toStringAsFixed(2)}'
          '${dark ? ' · TROPPO BUIO: serve più luce' : ''}';
    } catch (_) {}
  }
  StreamSubscription<ClickType>? _clickSub;
  bool _loaded = false;

  /// Versione del firmware letta al collegamento (es. v24.241.0836).
  String? firmwareVersion;
  bool _fwBusy = false;
  FirmwareStatus? _fwStatus;

  @override
  void initState() {
    super.initState();
    lens.addListener(_onLensChanged);
    // telecomandi e anelli Bluetooth che si presentano come tastiera
    HardwareKeyboard.instance.addHandler(_onKey);
    _init();
  }

  void _onLensChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _init() async {
    await settings.load();
    // archivio delle foto e PDF: solo nel telefono
    await archive.load();
    await pdfs.load();
    pdfs.addListener(_onLensChanged);
    if (mounted) setState(() => _loaded = true);
    // nel browser del PC si lavora solo col simulatore
    if (!kIsWeb) {
      try {
        await tryScanAndConnectAndStart(andRun: true);
      } catch (e) {
        _log.warning('connessione automatica non riuscita: $e');
      }
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _remoteTimer?.cancel();
    lens.removeListener(_onLensChanged);
    pdfs.removeListener(_onLensChanged);
    lens.dispose();
    _tapSub?.cancel();
    _clickSub?.cancel();
    _aeSub?.cancel();
    super.dispose();
  }

  // ------------------------------------------------------------ LensIO

  @override
  bool get glassesReady =>
      !_fwBusy && frame != null && currentState == ApplicationState.running;

  @override
  Future<List<List<Uint8List>>> captureZones() async {
    final doc = settings.documentMode;
    // modalità documento: 720x720 alla qualità massima; altrimenti più leggera e veloce
    resolution = doc ? 720 : 512;
    qualityIndex = doc ? 4 : 2;
    // le foto arrivano come le vede il sensore: le raddrizza photo_processing, una volta
    // sola e senza ricomprimerle
    upright = false;
    final burst = doc ? settings.burstCount.clamp(1, 3).toInt() : 1;

    // Pagina intera: il sensore è 1280x720 in verticale e la foto ne usa solo 720x720.
    // Con pan -140 e +140 si prendono la parte alta e quella bassa del sensore
    // (sovrapposte di 160 px) senza muovere la testa: quasi il doppio di area alla
    // stessa nitidezza, quindi ci si può tenere più vicini al foglio. Gli occhiali fanno
    // da soli uno scatto a vuoto quando cambia la zona e aspettano la testa ferma.
    final zones = doc && settings.pageScan ? const [-140, 140] : const [0];
    final result = <List<Uint8List>>[];
    try {
      for (final z in zones) {
        pan = z;
        final shots = <Uint8List>[];
        result.add(shots);
        for (var i = 0; i < burst; i++) {
          final (bytes, _) = await capture().timeout(const Duration(seconds: 20));
          shots.add(bytes);
        }
      }
    } catch (e) {
      // se almeno una foto è arrivata si usa quella; altrimenti l'errore arriva all'app
      if (!result.any((z) => z.isNotEmpty)) rethrow;
      _log.warning('Scatti incompleti: $e');
    } finally {
      pan = 0;
    }
    return result;
  }

  @override
  Future<void> showPage(LensPage page) async {
    final c = settings.effectiveColor;
    // 2 colori: nero (spento) e il colore del testo scelto
    final sprite = TxSprite(
      width: page.width,
      height: page.height,
      numColors: 2,
      paletteData: Uint8List.fromList([0, 0, 0, (c >> 16) & 0xFF, (c >> 8) & 0xFF, c & 0xFF]),
      pixelData: page.indices,
    );
    final block = TxImageSpriteBlock(
      image: sprite,
      spriteLineHeight: 20,
      progressiveRender: false,
      updatable: false,
    );
    if (block.isEmpty) return;
    await frame!.sendMessage(msgImageBlock, block.pack());
    for (final line in block.spriteLines) {
      await frame!.sendMessage(msgImageBlock, line.pack());
    }
  }

  @override
  Future<void> setDisplayOn(bool on) =>
      frame!.sendMessage(msgDisplayPower, TxCode(value: on ? 1 : 0).pack());

  @override
  Future<void> clearDisplay() => frame!.sendMessage(msgClear, TxCode(value: 0).pack());

  /// Luminosità e posizione dell'area di testo.
  Future<void> applyDisplaySettings() async {
    if (!glassesReady) return;
    await frame!.sendMessage(msgBrightness, TxCode(value: settings.brightness + 2).pack());
    final x = settings.posX, y = settings.posY;
    await frame!.sendMessage(
        msgPosition, Uint8List.fromList([(x >> 8) & 0xFF, x & 0xFF, (y >> 8) & 0xFF, y & 0xFF]));
  }

  // ------------------------------------------------ ciclo di vita occhiali

  /// L'SDK propone gli occhiali più vicini, di chiunque siano. Occhiali falsi potrebbero
  /// mandare foto e tap e ricevere le risposte, anche quelle basate sui PDF: si chiede
  /// conferma la prima volta e ogni volta che non sono quelli già confermati.
  @override
  Future<void> connectToScannedFrame(BrilliantScannedDevice device) async {
    final id = device.device.remoteId.str;
    if (id != settings.glassesId && !await _confirmGlasses(device.device.advName)) {
      currentState = ApplicationState.disconnected;
      if (mounted) setState(() {});
      return;
    }
    await super.connectToScannedFrame(device);
    if (currentState == ApplicationState.connected && id != settings.glassesId) {
      settings.glassesId = id;
      await settings.save();
    }
  }

  Future<bool> _confirmGlasses(String name) async {
    if (!mounted) return false;
    final label = name.isEmpty ? 'senza nome' : '"$name"';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Sono i tuoi occhiali?'),
        content: Text(
          '${settings.glassesId.isEmpty ? 'Trovati occhiali $label.' : 'Gli occhiali trovati ($label) non sono quelli usati finora.'}'
          '\n\nCollegali solo se sono i tuoi: riceveranno le risposte dell\'AI.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Non collegare')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Collega')),
        ],
      ),
    );
    return ok ?? false;
  }

  /// Lua ricorda gli script gia caricati (package.loaded) finche gli occhiali non si
  /// riavviano: senza questo, al secondo collegamento require("frame_app") non fa
  /// niente e sulla lente resta "Loading...". Qui li dimentichiamo prima di ricaricarli.
  @override
  Future<void> startApplication() async {
    try {
      await frame!.sendBreakSignal();
      await Future.delayed(const Duration(milliseconds: 500));
      await frame!.sendString(
        "for _,m in ipairs({'frame_app','data.min','battery.min','camera.min','code.min',"
        "'plain_text.min','image_sprite_block.min'}) do package.loaded[m]=nil end;print(0)",
        awaitResponse: true,
      );
    } catch (e) {
      _log.warning('Pulizia degli script precedenti non riuscita: $e');
    }
    try {
      final v = await frame!
          .sendString('print(frame.FIRMWARE_VERSION)', awaitResponse: true)
          .timeout(const Duration(seconds: 2));
      if (v != null && firmwareNumber(v) != null) {
        firmwareVersion = v.trim();
        if (mounted) setState(() {});
      }
    } catch (e) {
      _log.fine('Versione firmware non letta: $e');
    }
    await super.startApplication();
  }

  /// Sostituisce run() di BrilliantVisionAppState per usare la nostra finestra dei tap.
  @override
  Future<void> run() async {
    setState(() => currentState = ApplicationState.running);

    if (frame!.type == BrilliantDeviceType.halo) {
      await _clickSub?.cancel();
      _clickSub = RxClick().attach(frame!.dataResponse).listen(onClick);
      await frame!.sendMessage(msgClickSubs, TxCode(value: 1).pack());
    } else {
      await _aeSub?.cancel();
      _aeSub = frame!.dataResponse
          .where((d) => d.isNotEmpty && d[0] == msgAeInfo)
          .listen(_onAeInfo);
      await _tapSub?.cancel();
      // gli occhiali mandano il gesto già contato (1, 2 o 3 tap): la soglia qui serve
      // solo se arrivassero tap singoli
      _tapSub = RxTap(threshold: Duration(milliseconds: settings.tapWindowMs))
          .attach(frame!.dataResponse)
          .listen(onTap);
      // l'iscrizione ai tap parte con _sendGlassesSettings (in onRun)
    }
    await onRun();
  }

  /// Manda agli occhiali le impostazioni che li riguardano: finestra dei tap, esposizione
  /// automatica, luminosità e posizione del testo. All'avvio e quando si chiudono le
  /// impostazioni, così le modifiche valgono subito.
  Future<void> _sendGlassesSettings() async {
    if (!glassesReady) return;
    if (frame!.type == BrilliantDeviceType.frame) {
      // i tap li contano gli occhiali: gli mandiamo la finestra del gesto (in centesimi
      // di secondo) e ci rispondono col gesto completo
      final window = (settings.tapWindowMs / 10).round().clamp(20, 100).toInt();
      await frame!.sendMessage(msgTapSubs, TxCode(value: window).pack());

      // Esposizione automatica pensata per i fogli. L'obiettivo è misurato prima della
      // correzione gamma: 0.5 porta la carta a circa l'80% di bianco (l'SDK usa 0.1, che
      // la lascia grigio scuro). Sui firmware vecchi lo script usa i suoi valori.
      try {
        meteringIndex = 1; // CENTER_WEIGHTED
        exposure = settings.photoExposure.clamp(0.2, 0.8).toDouble();
        exposureSpeed = 0.5;
        // Prima allunga il tempo (fino a 3072 righe, circa 130 ms: gli occhiali aspettano
        // la testa ferma) e solo dopo alza il guadagno, fino a 8x (128; 16 = 1x).
        // Con poca luce è meglio amplificare sul sensore, prima della compressione JPEG,
        // che schiarire dopo una foto scura: il rumore "a righe" lo toglie il telefono.
        shutterLimit = 3072;
        analogGainLimit = 128;
        await updateAutoExpSettings();
      } catch (e) {
        _log.fine('Impostazioni di esposizione non inviate: $e');
      }
    }
    await applyDisplaySettings();
  }

  @override
  Future<void> onRun() async {
    await _sendGlassesSettings();
    await clearDisplay();
    await setDisplayOn(false); // a riposo il display resta spento
  }

  @override
  Future<void> onCancel() async {
    await _tapSub?.cancel();
    await _clickSub?.cancel();
    await _aeSub?.cancel();
    _tapSub = null;
    _clickSub = null;
    _aeSub = null;
  }

  @override
  Future<void> onTap(int taps) => lens.onTaps(taps);

  // ----------------------------------------------- telecomando / anello Bluetooth

  // Molti anelli e telecomandi Bluetooth si collegano al telefono come una tastiera.
  // Avanti (freccia destra/giù, pagina giù, spazio, invio, play): un tap, e premuto due o
  // tre volte di fila vale 2 o 3 tap. Indietro (freccia sinistra/su, pagina su): 2 tap.
  // Esc o cancella: 3 tap. I tasti del volume del telefono non arrivano alle app su iPhone.
  static final _tapKeys = {
    LogicalKeyboardKey.arrowRight,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.pageDown,
    LogicalKeyboardKey.space,
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
    LogicalKeyboardKey.select,
    LogicalKeyboardKey.mediaPlayPause,
    LogicalKeyboardKey.mediaPlay,
    LogicalKeyboardKey.mediaTrackNext,
    LogicalKeyboardKey.audioVolumeUp,
  };
  static final _backKeys = {
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.pageUp,
    LogicalKeyboardKey.mediaTrackPrevious,
    LogicalKeyboardKey.audioVolumeDown,
  };
  static final _cancelKeys = {
    LogicalKeyboardKey.escape,
    LogicalKeyboardKey.backspace,
    LogicalKeyboardKey.delete,
  };

  int _remoteCount = 0;
  Timer? _remoteTimer;

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent || !mounted) return false;
    // solo nella schermata principale (non mentre si scrive nelle impostazioni)
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final key = event.logicalKey;
    if (_tapKeys.contains(key)) {
      _remoteCount++;
      _remoteTimer?.cancel();
      _remoteTimer = Timer(Duration(milliseconds: settings.tapWindowMs), () {
        final n = _remoteCount.clamp(1, 3).toInt();
        _remoteCount = 0;
        lens.onTaps(n, source: 'telecomando');
      });
      return true;
    }
    final direct = _backKeys.contains(key) ? 2 : (_cancelKeys.contains(key) ? 3 : 0);
    if (direct > 0) {
      _remoteTimer?.cancel();
      _remoteCount = 0;
      lens.onTaps(direct, source: 'telecomando');
      return true;
    }
    // tasto non previsto: lo mostriamo, così si capisce cosa manda il telecomando
    final label = key.keyLabel.isNotEmpty ? key.keyLabel : 'codice ${key.keyId.toRadixString(16)}';
    lens.noteInput('tasto "$label" non usato');
    return false;
  }

  @override
  Future<void> onClick(ClickType type) {
    // Halo: click singolo = 1 tap, doppio = 2, lungo = 3
    final taps = switch (type) {
      ClickType.single => 1,
      ClickType.double => 2,
      ClickType.long => 3,
    };
    return lens.onTaps(taps);
  }

  // ---------------------------------------------------- foto dal telefono

  Future<void> _photoFromPhone(ImageSource source) async {
    try {
      final picked = await ImagePicker().pickImage(
        source: source,
        maxWidth: 1568,
        maxHeight: 1568,
        imageQuality: 85,
      );
      if (picked == null) return;
      await lens.addPhoto(await picked.readAsBytes());
    } catch (e) {
      _snack('Foto non disponibile: $e');
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _openArchive() => Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => ArchivePage(archive: archive, lens: lens),
      ));

  Future<void> _openPdfs() => Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => PdfPage(library: pdfs, settings: settings),
      ));

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => SettingsPage(settings: settings)),
    );
    try {
      await _sendGlassesSettings();
    } catch (e) {
      _log.warning('Impostazioni non inviate agli occhiali: $e');
    }
    await lens.refreshLayout();
    if (mounted) setState(() {});
  }

  // ------------------------------------------------------------------ UI

  String _connectionLabel() {
    switch (currentState) {
      case ApplicationState.disconnected:
        return 'Occhiali non collegati: simulatore attivo';
      case ApplicationState.scanning:
        return 'Ricerca occhiali… (dai un tap per svegliarli)';
      case ApplicationState.connecting:
        return 'Connessione…';
      case ApplicationState.connected:
        return 'Collegati: premi Start';
      case ApplicationState.starting:
        return 'Caricamento dell\'app sugli occhiali…';
      case ApplicationState.ready:
        return 'Pronti: premi ▶ per avviare';
      case ApplicationState.running:
        return 'Occhiali attivi';
      default:
        return currentState.name;
    }
  }

  // ------------------------------------------------ firmware degli occhiali

  Widget _firmwareCard() {
    final fw = firmwareVersion;
    final upToDate = fw != null && !firmwareNeedsUpdate(fw);
    final status = _fwStatus;
    return Card(
      margin: const EdgeInsets.only(top: 12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Firmware degli occhiali', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 4),
            Text(fw == null
                ? 'Versione non letta: collega gli occhiali. Incluso nell\'app: $kFirmwareVersion'
                : upToDate
                    ? 'Installato: $fw (aggiornato)'
                    : 'Installato: $fw · disponibile: $kFirmwareVersion'),
            if (status != null) ...[
              const SizedBox(height: 8),
              Text(status.message),
              if (status.progress != null || _fwBusy) ...[
                const SizedBox(height: 6),
                LinearProgressIndicator(value: status.progress),
              ],
            ],
            if (!upToDate) ...[
              const SizedBox(height: 8),
              FilledButton.tonal(
                onPressed: _fwBusy ? null : _confirmFirmwareUpdate,
                child: Text(_fwBusy
                    ? 'Aggiornamento in corso…'
                    : fw == null
                        ? 'Aggiorna o riprendi l\'aggiornamento'
                        : 'Aggiorna a $kFirmwareVersion'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _confirmFirmwareUpdate() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Aggiornare il firmware?'),
        content: Text(
          'Verrà installato il firmware ufficiale Brilliant $kFirmwareVersion, '
          'incluso nell\'app. Serve per le foto a 720×720, il bilanciamento del bianco '
          'automatico e un\'esposizione migliore.\n\n'
          'Prima di iniziare:\n'
          '• batteria degli occhiali almeno al 50%;\n'
          '• occhiali fuori dal cradle e svegli (un tap);\n'
          '• tieni il telefono vicino, Lente AI aperta e lo schermo acceso fino alla fine '
          '(circa 2–4 minuti).\n\n'
          'Quando la barra inizia a salire puoi rimettere gli occhiali sul cradle. '
          'Se si interrompe non si rompe nulla: gli occhiali restano in modalità '
          'aggiornamento e basta premere di nuovo il pulsante.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Annulla')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Aggiorna')),
        ],
      ),
    );
    if (ok == true) await _runFirmwareUpdate();
  }

  Future<void> _runFirmwareUpdate() async {
    setState(() {
      _fwBusy = true;
      _fwStatus = const FirmwareStatus('Avvio…');
    });
    await _tapSub?.cancel();
    await _clickSub?.cancel();
    _tapSub = null;
    _clickSub = null;

    final connected = currentState != ApplicationState.disconnected ? frame : null;
    try {
      await for (final s in FirmwareUpdater().run(connected, knownId: settings.glassesId)) {
        if (mounted) setState(() => _fwStatus = s);
      }
      if (mounted) {
        setState(() => _fwStatus =
            const FirmwareStatus('Fatto! Ricollego gli occhiali…', progress: 1, done: true));
      }
      firmwareVersion = null;
      // il dispositivo di prima può essere il bootloader: si riparte con una ricerca nuova
      frame = null;
      currentState = ApplicationState.disconnected;
      _fwBusy = false;
      await Future.delayed(const Duration(seconds: 6));
      await tryScanAndConnectAndStart(andRun: true);
      if (mounted) {
        setState(() => _fwStatus = FirmwareStatus(firmwareVersion != null
            ? 'Aggiornamento completato: ora c\'è $firmwareVersion.'
            : 'Aggiornamento completato. Se gli occhiali non si ricollegano, dai un tap '
                'e premi Connect; se non bastasse, in Impostazioni > Bluetooth dimentica '
                '"Frame" e riaccoppiali.'));
      }
    } catch (e) {
      _log.warning('Aggiornamento firmware non riuscito: $e');
      frame = null;
      currentState = ApplicationState.disconnected;
      if (mounted) {
        setState(() => _fwStatus = FirmwareStatus(
            'Aggiornamento non riuscito: $e\n'
            'Non è grave: se gli occhiali mostrano "Frame Update" stanno aspettando il firmware. '
            'Tienili vicini e premi di nuovo il pulsante.'));
      }
    } finally {
      _fwBusy = false;
      if (mounted) setState(() {});
    }
  }

  /// Anteprima dell'ultima foto: serve a vedere com'è davvero l'immagine della fotocamera.
  Widget _lastPhotoCard() {
    final photo = lens.lastPhoto!;
    Widget image(BoxFit fit, double? height) => Image.memory(
          photo,
          height: height,
          fit: fit,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => const Padding(
            padding: EdgeInsets.all(16),
            child: Text('Immagine danneggiata: il telefono non riesce a leggerla.',
                style: TextStyle(color: Colors.redAccent)),
          ),
        );
    return Card(
      margin: const EdgeInsets.only(top: 12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Ultima foto · ${lens.lastPhotoInfo}',
                style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 8),
            GestureDetector(
              onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => Scaffold(
                  appBar: AppBar(title: const Text('Ultima foto')),
                  backgroundColor: Colors.black,
                  body: InteractiveViewer(
                    maxScale: 6,
                    child: Center(child: image(BoxFit.contain, null)),
                  ),
                ),
              )),
              child: Center(child: image(BoxFit.contain, 220)),
            ),
            const SizedBox(height: 4),
            Text('Tocca la foto per ingrandirla', style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('Lente AI'),
        actions: [
          getBatteryWidget(),
          IconButton(
              icon: const Icon(Icons.photo_library_outlined),
              tooltip: 'Archivio foto',
              onPressed: _openArchive),
          IconButton(
              icon: const Icon(Icons.picture_as_pdf_outlined),
              tooltip: 'PDF di riferimento',
              onPressed: _openPdfs),
          IconButton(icon: const Icon(Icons.tune), tooltip: 'Impostazioni', onPressed: _openSettings),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Card(
            child: ListTile(
              leading: Icon(glassesReady ? Icons.visibility : Icons.visibility_off),
              title: Text(_connectionLabel()),
              subtitle: Text('${lens.modeLabel} · ${lens.gestureHelp}\n${lens.lastTapInfo}'),
              isThreeLine: true,
              trailing: Text(settings.provider == LlmProvider.gemini ? 'Gemini' : 'Claude'),
            ),
          ),
          const SizedBox(height: 12),
          _lensPreview(),
          const SizedBox(height: 8),
          _tapButtons(),
          const SizedBox(height: 12),
          _photoButtons(),
          const SizedBox(height: 12),
          _presetChips(),
          if (lens.lastPhoto != null) _lastPhotoCard(),
          if (lens.lastError != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(lens.lastError!, style: const TextStyle(color: Colors.redAccent)),
            ),
          if (lens.lastAnswer.isNotEmpty)
            Card(
              margin: const EdgeInsets.only(top: 12),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: SelectableText(lens.lastAnswer),
              ),
            ),
          if (!kIsWeb) _firmwareCard(),
        ],
      ),
      floatingActionButton:
          getFloatingActionButtonWidget(const Icon(Icons.play_arrow), const Icon(Icons.stop)),
      persistentFooterButtons: getFooterButtonsWidget(),
    );
  }

  /// Anteprima di quello che appare sulla lente (640x400).
  Widget _lensPreview() {
    final img = lens.preview;
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: AspectRatio(
        aspectRatio: 640 / 400,
        child: Container(
          color: Colors.black,
          child: FittedBox(
            fit: BoxFit.contain,
            child: SizedBox(
              width: 640,
              height: 400,
              child: Stack(
                children: [
                  if (img != null && lens.displayOn)
                    Positioned(
                      left: settings.posX == 0 ? (640 - img.width) / 2 : settings.posX.toDouble(),
                      top: settings.posY.toDouble(),
                      child: ColorFiltered(
                        colorFilter:
                            ColorFilter.mode(settings.effectiveFlutterColor, BlendMode.modulate),
                        child: RawImage(
                          image: img,
                          width: img.width.toDouble(),
                          height: img.height.toDouble(),
                          filterQuality: FilterQuality.none,
                        ),
                      ),
                    ),
                  if (!lens.displayOn)
                    const Center(
                      child: Text('display spento',
                          style: TextStyle(color: Colors.white24, fontSize: 28)),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _tapButtons() {
    return Row(
      children: [
        const Text('Simula: '),
        for (final n in [1, 2, 3])
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: OutlinedButton(
                onPressed: () => lens.onTaps(n, source: 'app'), child: Text('$n tap')),
          ),
      ],
    );
  }

  Widget _photoButtons() {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        if (!kIsWeb)
          FilledButton.icon(
            onPressed: () => _photoFromPhone(ImageSource.camera),
            icon: const Icon(Icons.photo_camera),
            label: const Text('Foto dal telefono'),
          ),
        OutlinedButton.icon(
          onPressed: () => _photoFromPhone(ImageSource.gallery),
          icon: const Icon(Icons.photo_library),
          label: const Text('Galleria'),
        ),
        if (lens.cart.isNotEmpty)
          FilledButton.tonalIcon(
            onPressed: lens.sendCart,
            icon: const Icon(Icons.send),
            label: Text('Invia (${lens.cart.length})'),
          ),
      ],
    );
  }

  Widget _presetChips() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final e in promptPresets.entries)
              ChoiceChip(
                label: Text(e.key),
                selected: settings.prompt == e.value,
                onSelected: (_) async {
                  setState(() => settings.prompt = e.value);
                  await settings.save();
                },
              ),
          ],
        ),
        const SizedBox(height: 6),
        Text('Prompt: ${settings.prompt}', style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(height: 6),
        ActionChip(
          avatar: Icon(pdfs.activeDocs.isEmpty ? Icons.picture_as_pdf_outlined : Icons.picture_as_pdf,
              size: 18),
          label: Text(pdfs.activeDocs.isEmpty
              ? 'Nessun PDF di riferimento'
              : 'PDF attivi: ${pdfs.activeDocs.length}'),
          onPressed: _openPdfs,
        ),
      ],
    );
  }
}
