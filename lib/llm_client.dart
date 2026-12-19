import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;

import 'settings.dart';

const String systemInstruction = '''
Le tue risposte vengono lette su un piccolo display di occhiali smart, a blocchi.
Rispondi in italiano, in testo semplice: niente markdown, niente asterischi, niente titoli, niente emoji.
Sii conciso e vai dritto al punto. Usa frasi brevi.
Le foto arrivano dalla piccola fotocamera degli occhiali, già raddrizzate e ripulite (bianco e
nero, contrasto alto, ingrandite): possono comunque essere un po' sfocate o storte, e in rari casi
ruotate di 90 gradi. Leggile con attenzione, ruotandole se serve.
Una foto può contenere una pagina intera ricomposta da due scatti: lungo la giunta il testo può
essere leggermente sdoppiato o spostato; leggilo una volta sola.
Se ci sono più foto, sono parti dello stesso documento, di solito dall'alto in basso; due foto
vicine possono sovrapporsi in parte: unisci il testo senza ripetere le righe doppie.
Non indovinare mai parole o numeri: se una parola o una cifra non è sicura, scrivila seguita
da (?), e se un pezzo è illeggibile scrivi [illeggibile]. Per numeri, dosi, date e valori
medici sii particolarmente prudente.''';

class LlmException implements Exception {
  final String message;
  final int? statusCode;
  LlmException(this.message, {this.statusCode});
  @override
  String toString() => message;
}

class LlmClient {
  static const _timeout = Duration(seconds: 90);

  /// Le foto degli occhiali sono JPEG; dalla galleria possono arrivare anche PNG.
  static String _mime(Uint8List b) =>
      (b.length > 4 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47)
          ? 'image/png'
          : 'image/jpeg';

  /// Prompt del primo passaggio della lettura in due passaggi.
  static const transcribePrompt =
      'Trascrivi fedelmente tutto il testo presente nelle foto, nell\'ordine di lettura, '
      'senza commenti. Riporta numeri, unità di misura e date esattamente come sono scritti.';

  static bool _isTranscription(String prompt) => prompt.toLowerCase().contains('trascriv');

  /// Invia prompt + foto (JPEG) al provider scelto e restituisce il testo della risposta.
  ///
  /// Lettura in due passaggi (documenti): per riassumere, tradurre o spiegare prima si
  /// chiede una trascrizione fedele, poi la risposta partendo da quel testo e dalle foto.
  /// Così l'AI non mescola la lettura con il ragionamento e inventa meno.
  static Future<String> ask({
    required AppSettings settings,
    required String prompt,
    required List<Uint8List> images,
  }) async {
    final twoPass = settings.twoPassReading &&
        settings.documentMode &&
        images.isNotEmpty &&
        !_isTranscription(prompt) &&
        prompt != promptPresets['Descrivi'];
    String text;
    if (twoPass) {
      final transcript = await _call(settings, transcribePrompt, images);
      text = await _call(
        settings,
        'Questa è la trascrizione del documento nelle foto (può contenere errori di lettura: '
        'nei punti dubbi controlla le foto):\n---\n$transcript\n---\n\nRichiesta: $prompt',
        images,
      );
    } else {
      text = await _call(settings, prompt, images);
    }
    return cleanForLens(text);
  }

  static Future<String> _call(AppSettings s, String prompt, List<Uint8List> images) =>
      switch (s.provider) {
        LlmProvider.gemini => _gemini(s, prompt, images),
        LlmProvider.claude => _claude(s, prompt, images),
      };

  /// Gemini 3 e successivi accettano la risoluzione per singola immagine.
  static bool _supportsPartResolution(String model) {
    final m = RegExp(r'gemini-(\d+)').firstMatch(model);
    return m != null && int.parse(m.group(1)!) >= 3;
  }

  /// Modello di riserva quando quello scelto è sovraccarico (503) o ha finito la quota (429).
  static const geminiFallback = 'gemini-3.5-flash-lite';

  /// Gemini a volte risponde "modello sovraccarico" (503): si riprova dopo qualche
  /// secondo e poi, se serve, si passa al modello di riserva.
  static Future<String> _gemini(AppSettings s, String prompt, List<Uint8List> images) async {
    if (s.geminiKey.isEmpty) throw LlmException('Manca la chiave API di Gemini (Impostazioni).');
    final models = [s.geminiModel, if (s.geminiModel != geminiFallback) geminiFallback];
    LlmException? last;
    for (final model in models) {
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          return await _geminiModel(s, model, prompt, images);
        } on LlmException catch (e) {
          last = e;
          final code = e.statusCode;
          if (code == 429) break; // quota finita per questo modello: si passa al prossimo
          if (code != 503 && code != 500 && code != 502 && code != 504) rethrow;
          if (attempt < 2) await Future.delayed(Duration(seconds: 2 + attempt * 3));
        }
      }
    }
    throw last ?? LlmException('Gemini non disponibile, riprova tra poco.');
  }

  static Future<String> _geminiModel(
      AppSettings s, String model, String prompt, List<Uint8List> images) async {
    final ultra = s.aiHighDetail && images.isNotEmpty && _supportsPartResolution(model);
    try {
      return await _geminiRequest(s, model, prompt, images, ultra: ultra);
    } on LlmException catch (e) {
      // se il modello non accetta la risoluzione massima, si riprova con quella normale
      if (ultra && e.statusCode == 400) {
        return _geminiRequest(s, model, prompt, images, ultra: false);
      }
      rethrow;
    }
  }

  static Future<String> _geminiRequest(
      AppSettings s, String model, String prompt, List<Uint8List> images,
      {required bool ultra}) async {
    final uri = Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent');

    final body = {
      'systemInstruction': {
        'parts': [
          {'text': systemInstruction}
        ]
      },
      'contents': [
        {
          'role': 'user',
          'parts': [
            for (final img in images)
              {
                'inlineData': {'mimeType': _mime(img), 'data': base64Encode(img)},
                // risoluzione massima per singola immagine (circa 2240 token): il testo
                // piccolo delle foto degli occhiali si legge meglio
                if (ultra) 'mediaResolution': {'level': 'MEDIA_RESOLUTION_ULTRA_HIGH'},
              },
            {'text': prompt},
          ]
        }
      ],
    };

    final res = await http
        .post(uri,
            headers: {'Content-Type': 'application/json', 'x-goog-api-key': s.geminiKey},
            body: jsonEncode(body))
        .timeout(_timeout);

    final json = _decode(res);
    final candidates = json['candidates'] as List?;
    if (candidates == null || candidates.isEmpty) {
      throw LlmException('Gemini non ha restituito risposte: ${res.body}');
    }
    final parts = (candidates.first['content']?['parts'] as List?) ?? [];
    return parts.map((p) => p['text'] ?? '').join('\n').trim();
  }

  static Future<String> _claude(AppSettings s, String prompt, List<Uint8List> images) async {
    if (s.claudeKey.isEmpty) throw LlmException('Manca la chiave API di Claude (Impostazioni).');

    final uri = Uri.parse('https://api.anthropic.com/v1/messages');
    final headers = {
      'content-type': 'application/json',
      'x-api-key': s.claudeKey,
      'anthropic-version': '2023-06-01',
      // solo per i test nel browser del PC
      if (kIsWeb) 'anthropic-dangerous-direct-browser-access': 'true',
    };

    final body = {
      'model': s.claudeModel,
      // una pagina trascritta può superare i 1000 token
      'max_tokens': 4096,
      'system': systemInstruction,
      'messages': [
        {
          'role': 'user',
          'content': [
            for (final img in images)
              {
                'type': 'image',
                'source': {'type': 'base64', 'media_type': _mime(img), 'data': base64Encode(img)}
              },
            {'type': 'text', 'text': prompt},
          ]
        }
      ],
    };

    final res = await http.post(uri, headers: headers, body: jsonEncode(body)).timeout(_timeout);
    final json = _decode(res);
    final content = (json['content'] as List?) ?? [];
    return content.where((c) => c['type'] == 'text').map((c) => c['text']).join('\n').trim();
  }

  static Map<String, dynamic> _decode(http.Response res) {
    Map<String, dynamic>? json;
    try {
      json = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    } catch (_) {}

    if (res.statusCode != 200) {
      final msg = json?['error']?['message'] ?? res.body;
      throw LlmException('Errore ${res.statusCode}: $msg', statusCode: res.statusCode);
    }
    if (json == null) throw LlmException('Risposta non valida dal server.');
    return json;
  }

  /// Toglie i residui di markdown che il display non sa mostrare.
  static String cleanForLens(String text) {
    return text
        .replaceAll(RegExp(r'\*\*|__|`'), '')
        .replaceAll(RegExp(r'^\s{0,3}#{1,6}\s*', multiLine: true), '')
        .replaceAll(RegExp(r'^\s*[\*\-•]\s+', multiLine: true), '· ')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }
}
