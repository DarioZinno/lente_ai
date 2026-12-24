import 'dart:convert';
import 'dart:ui' show Color;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum LlmProvider { gemini, claude }

/// Colori disponibili per il testo sulla lente (ARGB).
const Map<String, int> textColors = {
  'Bianco': 0xFFFFFFFF,
  'Verde': 0xFF50FF70,
  'Ambra': 0xFFFFB020,
  'Ciano': 0xFF40E0FF,
  'Giallo': 0xFFFFF060,
  'Rosso': 0xFFFF4848,
};

/// Prompt pronti, selezionabili dalla schermata principale.
const Map<String, String> promptPresets = {
  'Descrivi': 'Descrivi cosa vedi in poche frasi.',
  'Riassumi': 'Riassumi il documento nelle foto: punti principali, date e importi importanti.',
  'Trascrivi': 'Trascrivi fedelmente il testo presente nelle foto.',
  'Traduci': 'Traduci in italiano il testo presente nelle foto.',
  'Spiega': 'Spiegami in modo semplice cosa mostrano le foto.',
};

class AppSettings {
  // LLM
  String prompt = promptPresets['Descrivi']!;
  LlmProvider provider = LlmProvider.gemini;
  // per i documenti servono modelli che leggano bene il testo piccolo
  String geminiModel = 'gemini-3.8-flash';
  String claudeModel = 'claude-sonnet-5-5';
  bool twoPassReading = true; // prima trascrive il documento, poi risponde partendo dal testo
  bool aiHighDetail = true; // Gemini: risoluzione massima delle immagini (più token, testo più leggibile)
  String geminiKey = '';
  String claudeKey = '';

  // Display
  int brightness = -2; // da -2 a 2
  String colorName = 'Bianco';
  double colorIntensity = 0.7; // da 0.2 a 1.0
  double fontSize = 30;
  double lineSpacing = 1.15;
  int areaWidth = 600; // pixel, massimo 640
  int areaHeight = 360; // pixel, massimo 400
  int posX = 0; // 0 = centrato
  int posY = 1;

  // Comportamento
  int tapWindowMs = 450; // finestra per contare i tap (contati sugli occhiali)
  bool simpleTaps = true; // 1 tap = scatta (il gesto più affidabile)
  int sleepSeconds = 0; // spegnimento automatico della risposta (0 = mai: resta finché la chiudi)
  bool documentMode = true; // foto 720x720 qualità massima, raffica fusa, zone unite
  bool enhancePhotos = true; // correzione luce, contrasto, ingrandimento, nitidezza
  // Luminosità obiettivo dell'esposizione automatica (misurata prima della correzione
  // gamma): 0.5 porta la carta a circa l'80% di bianco. L'SDK usa 0.1 (carta grigio scuro).
  double photoExposure = 0.5;
  int photoRotation = 0; // correzione in più, se le foto arrivassero storte: 0, 90, 180, 270
  int burstCount = 2; // scatti per zona in modalità documento: fusi in uno
  bool pageScan = true; // documento: parte alta e bassa del sensore con un solo gesto

  /// Occhiali confermati dall'utente (identificativo Bluetooth); vuoto = nessuno.
  String glassesId = '';

  /// Versione del formato delle impostazioni salvate (per aggiornare i vecchi valori).
  static const _currentVersion = 3;
  int _version = _currentVersion;

  /// Colore del testo già scalato per l'intensità.
  int get effectiveColor {
    final base = textColors[colorName] ?? 0xFFFFFFFF;
    int ch(int shift) => (((base >> shift) & 0xFF) * colorIntensity).round().clamp(0, 255).toInt();
    return 0xFF000000 | (ch(16) << 16) | (ch(8) << 8) | ch(0);
  }

  Color get effectiveFlutterColor => Color(effectiveColor);

  static const _prefsKey = 'lente_ai_settings';
  static const _storage = FlutterSecureStorage();

  Map<String, dynamic> _toJson() => {
        'prompt': prompt,
        'provider': provider.name,
        'geminiModel': geminiModel,
        'claudeModel': claudeModel,
        'brightness': brightness,
        'colorName': colorName,
        'colorIntensity': colorIntensity,
        'fontSize': fontSize,
        'lineSpacing': lineSpacing,
        'areaWidth': areaWidth,
        'areaHeight': areaHeight,
        'posX': posX,
        'posY': posY,
        'version': _version,
        'tapWindowMs': tapWindowMs,
        'simpleTaps': simpleTaps,
        'twoPassReading': twoPassReading,
        'aiHighDetail': aiHighDetail,
        'sleepSeconds': sleepSeconds,
        'documentMode': documentMode,
        'enhancePhotos': enhancePhotos,
        'photoExposure': photoExposure,
        'photoRotation': photoRotation,
        'burstCount': burstCount,
        'pageScan': pageScan,
        'glassesId': glassesId,
      };

  void _fromJson(Map<String, dynamic> j) {
    prompt = j['prompt'] ?? prompt;
    provider = LlmProvider.values.firstWhere((p) => p.name == j['provider'], orElse: () => provider);
    geminiModel = j['geminiModel'] ?? geminiModel;
    claudeModel = j['claudeModel'] ?? claudeModel;
    brightness = j['brightness'] ?? brightness;
    colorName = j['colorName'] ?? colorName;
    colorIntensity = (j['colorIntensity'] ?? colorIntensity).toDouble();
    fontSize = (j['fontSize'] ?? fontSize).toDouble();
    lineSpacing = (j['lineSpacing'] ?? lineSpacing).toDouble();
    areaWidth = j['areaWidth'] ?? areaWidth;
    areaHeight = j['areaHeight'] ?? areaHeight;
    posX = j['posX'] ?? posX;
    posY = j['posY'] ?? posY;
    _version = j['version'] ?? 1;
    tapWindowMs = j['tapWindowMs'] ?? tapWindowMs;
    simpleTaps = j['simpleTaps'] ?? simpleTaps;
    twoPassReading = j['twoPassReading'] ?? twoPassReading;
    aiHighDetail = j['aiHighDetail'] ?? aiHighDetail;
    sleepSeconds = j['sleepSeconds'] ?? sleepSeconds;
    documentMode = j['documentMode'] ?? documentMode;
    enhancePhotos = j['enhancePhotos'] ?? enhancePhotos;
    photoExposure = (j['photoExposure'] ?? photoExposure).toDouble();
    photoRotation = j['photoRotation'] ?? photoRotation;
    burstCount = j['burstCount'] ?? burstCount;
    pageScan = j['pageScan'] ?? pageScan;
    glassesId = j['glassesId'] ?? glassesId;
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    var migrated = false;
    if (raw != null) {
      try {
        _fromJson(jsonDecode(raw) as Map<String, dynamic>);
        migrated = _migrate();
      } catch (_) {
        // impostazioni corrotte: si tengono i valori predefiniti
      }
    }
    // le chiavi API stanno nel portachiavi del telefono, non nelle preferenze
    geminiKey = await _storage.read(key: 'gemini_key') ?? '';
    claudeKey = await _storage.read(key: 'claude_key') ?? '';
    if (migrated) await save();
  }

  /// Aggiorna le impostazioni salvate dalle versioni precedenti dell'app.
  bool _migrate() {
    if (_version >= _currentVersion) return false;
    if (_version < 2) {
      // ora la rotazione del sensore è applicata dall'app: la vecchia correzione va azzerata
      photoRotation = 0;
      // il vecchio pannello della fotocamera poteva salvare valori estremi (fino a 1.0)
      photoExposure = 0.5;
      burstCount = 2;
      if (tapWindowMs < 450) tapWindowMs = 450;
      // modelli predefiniti precedenti -> modelli più adatti ai documenti
      if (geminiModel == 'gemini-3.1-flash-lite') geminiModel = 'gemini-3.8-flash';
      if (claudeModel == 'claude-haiku-5-5') claudeModel = 'claude-sonnet-5-5';
    }
    if (_version < 3) {
      // la risposta non deve sparire da sola: si chiude con 2 tap
      sleepSeconds = 0;
    }
    _version = _currentVersion;
    return true;
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, jsonEncode(_toJson()));
    await _storage.write(key: 'gemini_key', value: geminiKey);
    await _storage.write(key: 'claude_key', value: claudeKey);
  }
}
