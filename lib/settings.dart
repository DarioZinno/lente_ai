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
  String geminiModel = 'gemini-3.1-flash-lite';
  String claudeModel = 'claude-haiku-5-5';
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
  int tapWindowMs = 350; // finestra per contare i tap
  int sleepSeconds = 15; // spegnimento display in lettura (0 = mai)
  bool documentMode = true; // foto 720x720 qualità massima
  bool enhancePhotos = true; // bianco e nero + contrasto + nitidezza prima dell'invio
  double photoExposure = 0.3; // luminosità obiettivo dell'esposizione automatica (firmware nuovi)
  int photoRotation = 0; // rotazione in più delle foto degli occhiali: 0, 90, 180, 270
  int burstCount = 3; // scatti per foto in modalità documento: si tiene il più nitido
  bool pageScan = true; // documento: parte alta e bassa del sensore con un solo gesto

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
        'tapWindowMs': tapWindowMs,
        'sleepSeconds': sleepSeconds,
        'documentMode': documentMode,
        'enhancePhotos': enhancePhotos,
        'photoExposure': photoExposure,
        'photoRotation': photoRotation,
        'burstCount': burstCount,
        'pageScan': pageScan,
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
    tapWindowMs = j['tapWindowMs'] ?? tapWindowMs;
    sleepSeconds = j['sleepSeconds'] ?? sleepSeconds;
    documentMode = j['documentMode'] ?? documentMode;
    enhancePhotos = j['enhancePhotos'] ?? enhancePhotos;
    photoExposure = (j['photoExposure'] ?? photoExposure).toDouble();
    photoRotation = j['photoRotation'] ?? photoRotation;
    burstCount = j['burstCount'] ?? burstCount;
    pageScan = j['pageScan'] ?? pageScan;
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw != null) {
      try {
        _fromJson(jsonDecode(raw) as Map<String, dynamic>);
      } catch (_) {
        // impostazioni corrotte: si tengono i valori predefiniti
      }
    }
    // le chiavi API stanno nel portachiavi del telefono, non nelle preferenze
    geminiKey = await _storage.read(key: 'gemini_key') ?? '';
    claudeKey = await _storage.read(key: 'claude_key') ?? '';
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, jsonEncode(_toJson()));
    await _storage.write(key: 'gemini_key', value: geminiKey);
    await _storage.write(key: 'claude_key', value: claudeKey);
  }
}
