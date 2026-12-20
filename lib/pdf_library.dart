import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Un PDF di riferimento: l'AI lo legge insieme alle foto quando è attivo.
class PdfDoc {
  final String id;
  String name;
  final int size;
  bool active;
  final DateTime addedAt;

  /// Copia caricata su Gemini (File API): vale 48 ore, poi va ricaricata.
  String? geminiUri;
  DateTime? geminiUploadedAt;

  PdfDoc(this.id, this.name, this.size, this.active, this.addedAt,
      {this.geminiUri, this.geminiUploadedAt});

  /// La copia su Gemini è ancora valida (con margine sulle 48 ore).
  bool get geminiFresh =>
      geminiUri != null &&
      geminiUploadedAt != null &&
      DateTime.now().difference(geminiUploadedAt!) < const Duration(hours: 46);

  Map<String, dynamic> toJson() => {
        'id': id,
        'n': name,
        's': size,
        'a': active,
        't': addedAt.toIso8601String(),
        if (geminiUri != null) 'gu': geminiUri,
        if (geminiUploadedAt != null) 'gt': geminiUploadedAt!.toIso8601String(),
      };

  static PdfDoc fromJson(Map<String, dynamic> j) => PdfDoc(
        j['id'] as String,
        j['n'] as String? ?? 'documento.pdf',
        (j['s'] as num?)?.toInt() ?? 0,
        j['a'] as bool? ?? true,
        DateTime.tryParse(j['t'] as String? ?? '') ?? DateTime.now(),
        geminiUri: j['gu'] as String?,
        geminiUploadedAt: DateTime.tryParse(j['gt'] as String? ?? ''),
      );
}

/// Libreria dei PDF di riferimento, salvata solo nel telefono (cartella privata dell'app).
/// I PDF attivi vengono mandati all'AI insieme alle foto: gli occhiali non c'entrano.
class PdfLibrary extends ChangeNotifier {
  final List<PdfDoc> docs = [];
  Directory? _dir;
  Future<void> _saving = Future.value();

  bool get ready => _dir != null;

  List<PdfDoc> get activeDocs => [for (final d in docs) if (d.active) d];

  int get activeBytes => activeDocs.fold(0, (n, d) => n + d.size);

  Future<void> load() async {
    try {
      final docsDir = await getApplicationDocumentsDirectory();
      final dir = Directory('${docsDir.path}/pdf');
      if (!await dir.exists()) await dir.create(recursive: true);
      _dir = dir;
      final index = File('${dir.path}/index.json');
      if (await index.exists()) {
        final list = jsonDecode(await index.readAsString()) as List;
        docs
          ..clear()
          ..addAll([for (final e in list) PdfDoc.fromJson(Map<String, dynamic>.from(e as Map))]);
        docs.removeWhere((d) => !File(_path(d.id)).existsSync());
      }
    } catch (e) {
      debugPrint('Libreria PDF non caricata: $e');
    }
    notifyListeners();
  }

  String _path(String id) => '${_dir!.path}/$id.pdf';

  Future<Uint8List> readBytes(PdfDoc d) => File(_path(d.id)).readAsBytes();

  /// Aggiunge un PDF (copiato nella cartella dell'app). Lancia un errore se non è un PDF.
  Future<PdfDoc> add(String name, Uint8List bytes) async {
    if (_dir == null) throw StateError('Libreria non pronta');
    if (bytes.length < 5 || String.fromCharCodes(bytes.sublist(0, 5)) != '%PDF-') {
      throw const FormatException('Il file non è un PDF');
    }
    final now = DateTime.now();
    final id = '${now.microsecondsSinceEpoch}';
    await File(_path(id)).writeAsBytes(bytes, flush: true);
    final doc = PdfDoc(id, name, bytes.length, true, now);
    docs.add(doc);
    notifyListeners();
    await _save();
    return doc;
  }

  Future<void> remove(PdfDoc d) async {
    docs.removeWhere((x) => x.id == d.id);
    notifyListeners();
    try {
      final f = File(_path(d.id));
      if (await f.exists()) await f.delete();
    } catch (e) {
      debugPrint('PDF non cancellato: $e');
    }
    await _save();
  }

  Future<void> setActive(PdfDoc d, bool active) async {
    d.active = active;
    notifyListeners();
    await _save();
  }

  /// Ricorda la copia caricata su Gemini, così non si ricarica a ogni domanda.
  Future<void> rememberGemini(PdfDoc d, String uri) async {
    d.geminiUri = uri;
    d.geminiUploadedAt = DateTime.now();
    await _save();
  }

  /// Dimentica tutte le copie su Gemini (es. scadute o chiave API cambiata).
  Future<void> forgetGemini() async {
    for (final d in docs) {
      d.geminiUri = null;
      d.geminiUploadedAt = null;
    }
    await _save();
  }

  Future<void> _save() {
    _saving = _saving.then((_) async {
      if (_dir == null) return;
      try {
        final tmp = File('${_dir!.path}/index.json.tmp');
        await tmp.writeAsString(jsonEncode([for (final d in docs) d.toJson()]), flush: true);
        await tmp.rename('${_dir!.path}/index.json');
      } catch (e) {
        debugPrint('Elenco dei PDF non salvato: $e');
      }
    });
    return _saving;
  }
}
