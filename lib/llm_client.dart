import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;

import 'settings.dart';

const String systemInstruction = '''
Le tue risposte vengono lette su un piccolo display di occhiali smart, a blocchi.
Rispondi in italiano, in testo semplice: niente markdown, niente asterischi, niente titoli, niente emoji.
Sii conciso e vai dritto al punto. Usa frasi brevi.
Le foto arrivano dalla piccola fotocamera degli occhiali: possono essere un po' sfocate,
in bianco e nero, storte o ruotate di 90 gradi. Leggile con attenzione, ruotandole se serve.
Se ci sono più foto, sono parti dello stesso documento, di solito dall'alto in basso; due foto
vicine possono sovrapporsi in parte: unisci il testo senza ripetere le righe doppie.
Non indovinare mai parole o numeri: se una parola o una cifra non è sicura, scrivila seguita
da (?), e se un pezzo è illeggibile scrivi [illeggibile]. Per numeri, dosi, date e valori
medici sii particolarmente prudente.''';

class LlmException implements Exception {
  final String message;
  LlmException(this.message);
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

  /// Invia prompt + foto (JPEG) al provider scelto e restituisce il testo della risposta.
  static Future<String> ask({
    required AppSettings settings,
    required String prompt,
    required List<Uint8List> images,
  }) async {
    final String text;
    switch (settings.provider) {
      case LlmProvider.gemini:
        text = await _gemini(settings, prompt, images);
      case LlmProvider.claude:
        text = await _claude(settings, prompt, images);
    }
    return cleanForLens(text);
  }

  static Future<String> _gemini(AppSettings s, String prompt, List<Uint8List> images) async {
    if (s.geminiKey.isEmpty) throw LlmException('Manca la chiave API di Gemini (Impostazioni).');

    final uri = Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/${s.geminiModel}:generateContent');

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
                'inlineData': {'mimeType': _mime(img), 'data': base64Encode(img)}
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
      'max_tokens': 1024,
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
      throw LlmException('Errore ${res.statusCode}: $msg');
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
