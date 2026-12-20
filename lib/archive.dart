import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Una domanda fatta su una foto e la risposta ricevuta.
class ArchiveAnswer {
  final String prompt;
  final String answer;
  final DateTime at;

  ArchiveAnswer(this.prompt, this.answer, this.at);

  Map<String, dynamic> toJson() => {'p': prompt, 'a': answer, 't': at.toIso8601String()};

  static ArchiveAnswer fromJson(Map<String, dynamic> j) => ArchiveAnswer(
        j['p'] as String? ?? '',
        j['a'] as String? ?? '',
        DateTime.tryParse(j['t'] as String? ?? '') ?? DateTime.now(),
      );
}

/// Una foto dell'archivio (quella elaborata, la stessa che ha visto l'AI).
class ArchivePhoto {
  final String id;
  final DateTime createdAt;

  /// 'occhiali' o 'telefono'.
  final String source;

  /// Dettagli dello scatto (zone, scatti fusi, luce…).
  final String info;
  final List<ArchiveAnswer> answers;

  ArchivePhoto(this.id, this.createdAt, this.source, this.info, this.answers);

  Map<String, dynamic> toJson() => {
        'id': id,
        't': createdAt.toIso8601String(),
        's': source,
        'i': info,
        'q': [for (final a in answers) a.toJson()],
      };

  static ArchivePhoto fromJson(Map<String, dynamic> j) => ArchivePhoto(
        j['id'] as String,
        DateTime.tryParse(j['t'] as String? ?? '') ?? DateTime.now(),
        j['s'] as String? ?? '',
        j['i'] as String? ?? '',
        [
          for (final a in (j['q'] as List? ?? const []))
            ArchiveAnswer.fromJson(Map<String, dynamic>.from(a as Map))
        ],
      );
}

/// Archivio delle foto, salvato solo nel telefono (cartella privata dell'app):
/// ogni foto è un file JPEG, l'elenco con date, domande e risposte è in index.json.
/// Gli occhiali non c'entrano: le foto arrivano già al telefono.
class PhotoArchive extends ChangeNotifier {
  /// Dalla più recente alla più vecchia.
  final List<ArchivePhoto> photos = [];
  Directory? _dir;
  Future<void> _saving = Future.value();
  int _counter = 0;

  bool get ready => _dir != null;

  Future<void> load() async {
    try {
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory('${docs.path}/archivio');
      if (!await dir.exists()) await dir.create(recursive: true);
      _dir = dir;
      final index = File('${dir.path}/index.json');
      if (await index.exists()) {
        final list = jsonDecode(await index.readAsString()) as List;
        photos
          ..clear()
          ..addAll([
            for (final e in list) ArchivePhoto.fromJson(Map<String, dynamic>.from(e as Map))
          ]);
        // solo le foto il cui file esiste ancora
        photos.removeWhere((p) => !File(_path(p.id)).existsSync());
      }
    } catch (e) {
      debugPrint('Archivio non caricato: $e');
    }
    notifyListeners();
  }

  String _path(String id) => '${_dir!.path}/$id.jpg';

  File fileOf(ArchivePhoto p) => File(_path(p.id));

  ArchivePhoto? byId(String id) {
    for (final p in photos) {
      if (p.id == id) return p;
    }
    return null;
  }

  /// Salva una foto nuova e restituisce il suo id (null se l'archivio non è disponibile).
  Future<String?> add(Uint8List jpeg, {required String source, String info = ''}) async {
    if (_dir == null) return null;
    final now = DateTime.now();
    final id = '${now.microsecondsSinceEpoch}_${_counter++}';
    try {
      await File(_path(id)).writeAsBytes(jpeg, flush: true);
    } catch (e) {
      debugPrint('Foto non salvata nell\'archivio: $e');
      return null;
    }
    photos.insert(0, ArchivePhoto(id, now, source, info, []));
    notifyListeners();
    await _save();
    return id;
  }

  /// Aggiunge domanda e risposta alle foto inviate insieme.
  Future<void> addAnswer(Iterable<String> ids, String prompt, String answer) async {
    final now = DateTime.now();
    var changed = false;
    for (final id in ids) {
      final p = byId(id);
      if (p != null) {
        p.answers.add(ArchiveAnswer(prompt, answer, now));
        changed = true;
      }
    }
    if (!changed) return;
    notifyListeners();
    await _save();
  }

  Future<void> delete(Iterable<String> ids) async {
    final set = ids.toSet();
    if (set.isEmpty || _dir == null) return;
    photos.removeWhere((p) => set.contains(p.id));
    notifyListeners();
    for (final id in set) {
      try {
        final f = File(_path(id));
        if (await f.exists()) await f.delete();
      } catch (e) {
        debugPrint('File non cancellato: $e');
      }
    }
    await _save();
  }

  /// Spazio occupato dalle foto, in byte.
  Future<int> sizeOnDisk() async {
    var total = 0;
    for (final p in List.of(photos)) {
      try {
        total += await fileOf(p).length();
      } catch (_) {}
    }
    return total;
  }

  /// Le scritture dell'elenco vanno una dopo l'altra, mai sovrapposte.
  Future<void> _save() {
    _saving = _saving.then((_) async {
      if (_dir == null) return;
      try {
        final tmp = File('${_dir!.path}/index.json.tmp');
        await tmp.writeAsString(jsonEncode([for (final p in photos) p.toJson()]), flush: true);
        await tmp.rename('${_dir!.path}/index.json');
      } catch (e) {
        debugPrint('Elenco dell\'archivio non salvato: $e');
      }
    });
    return _saving;
  }
}
