import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:gal/gal.dart';

import 'archive.dart';
import 'lens_controller.dart';

String _date(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(t.day)}/${two(t.month)}/${t.year} ${two(t.hour)}:${two(t.minute)}';
}

/// Salva le foto nel Rullino dell'iPhone (la prima volta iOS chiede il permesso).
Future<String> _saveToCameraRoll(PhotoArchive archive, List<ArchivePhoto> list) async {
  var saved = 0;
  for (final p in list) {
    try {
      final Uint8List bytes = await archive.fileOf(p).readAsBytes();
      await Gal.putImageBytes(bytes, name: 'lente_ai_${p.id}');
      saved++;
    } catch (e) {
      return saved == 0
          ? 'Non salvata nel Rullino: $e'
          : 'Salvate $saved foto su ${list.length}, poi errore: $e';
    }
  }
  return saved == 1 ? 'Foto salvata nel Rullino' : '$saved foto salvate nel Rullino';
}

Future<bool> _confirmDelete(BuildContext context, int n) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(n == 1 ? 'Eliminare la foto?' : 'Eliminare $n foto?'),
      content: const Text('Vengono cancellate dall\'app insieme alle risposte. '
          'Le copie già salvate nel Rullino restano.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Annulla')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Elimina')),
      ],
    ),
  );
  return ok ?? false;
}

/// Archivio di tutte le foto (dagli occhiali e dal telefono), salvate solo nell'app.
/// Tocca una foto per aprirla; tieni premuto per selezionarne più di una.
class ArchivePage extends StatefulWidget {
  final PhotoArchive archive;
  final LensController lens;

  const ArchivePage({super.key, required this.archive, required this.lens});

  @override
  State<ArchivePage> createState() => _ArchivePageState();
}

class _ArchivePageState extends State<ArchivePage> {
  final Set<String> _selected = {};
  String _size = '';

  PhotoArchive get archive => widget.archive;

  @override
  void initState() {
    super.initState();
    archive.addListener(_changed);
    _updateSize();
  }

  @override
  void dispose() {
    archive.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    _selected.removeWhere((id) => archive.byId(id) == null);
    setState(() {});
    _updateSize();
  }

  Future<void> _updateSize() async {
    final bytes = await archive.sizeOnDisk();
    if (mounted) setState(() => _size = '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB');
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  List<ArchivePhoto> get _selectedPhotos =>
      [for (final p in archive.photos) if (_selected.contains(p.id)) p];

  Future<void> _saveSelected() async {
    final msg = await _saveToCameraRoll(archive, _selectedPhotos);
    setState(_selected.clear);
    _snack(msg);
  }

  Future<void> _deleteSelected() async {
    if (!await _confirmDelete(context, _selected.length)) return;
    await archive.delete(Set.of(_selected));
    setState(_selected.clear);
  }

  @override
  Widget build(BuildContext context) {
    final selecting = _selected.isNotEmpty;
    final photos = archive.photos;
    return Scaffold(
      appBar: AppBar(
        title: Text(selecting ? '${_selected.length} selezionate' : 'Archivio foto'),
        leading: selecting
            ? IconButton(icon: const Icon(Icons.close), onPressed: () => setState(_selected.clear))
            : null,
        actions: selecting
            ? [
                IconButton(
                    icon: const Icon(Icons.select_all),
                    tooltip: 'Seleziona tutte',
                    onPressed: () => setState(() => _selected.addAll(photos.map((p) => p.id)))),
                IconButton(
                    icon: const Icon(Icons.download),
                    tooltip: 'Salva nel Rullino',
                    onPressed: _saveSelected),
                IconButton(
                    icon: const Icon(Icons.delete_outline),
                    tooltip: 'Elimina',
                    onPressed: _deleteSelected),
              ]
            : null,
      ),
      body: photos.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text('Ancora nessuna foto.\nLe foto degli occhiali e del telefono '
                    'compariranno qui, con le domande e le risposte.',
                    textAlign: TextAlign.center),
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                  child: Text(
                      '${photos.length} foto${_size.isNotEmpty ? ' · $_size' : ''} · '
                      'tieni premuto per selezionare',
                      style: Theme.of(context).textTheme.bodySmall),
                ),
                Expanded(
                  child: GridView.builder(
                    padding: const EdgeInsets.all(4),
                    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 3, mainAxisSpacing: 4, crossAxisSpacing: 4),
                    itemCount: photos.length,
                    itemBuilder: (context, i) => _tile(photos[i], selecting),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _tile(ArchivePhoto p, bool selecting) {
    final selected = _selected.contains(p.id);
    return GestureDetector(
      onTap: () {
        if (selecting) {
          setState(() => selected ? _selected.remove(p.id) : _selected.add(p.id));
        } else {
          Navigator.of(context).push(MaterialPageRoute(
            builder: (_) => ArchivePhotoPage(archive: archive, lens: widget.lens, photo: p),
          ));
        }
      },
      onLongPress: () => setState(() => _selected.add(p.id)),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Container(
            color: Colors.black,
            child: Image.file(
              archive.fileOf(p),
              fit: BoxFit.cover,
              // miniatura: decodificata piccola, così la griglia resta leggera
              cacheWidth: 300,
              errorBuilder: (_, __, ___) => const Icon(Icons.broken_image),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Container(
              color: Colors.black54,
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(_date(p.createdAt),
                        style: const TextStyle(fontSize: 10, color: Colors.white),
                        overflow: TextOverflow.ellipsis),
                  ),
                  if (p.answers.isNotEmpty)
                    const Icon(Icons.chat_bubble_outline, size: 12, color: Colors.white),
                ],
              ),
            ),
          ),
          if (selecting)
            Positioned(
              top: 4,
              right: 4,
              child: Icon(selected ? Icons.check_circle : Icons.radio_button_unchecked,
                  color: selected ? Colors.lightGreenAccent : Colors.white70),
            ),
        ],
      ),
    );
  }
}

/// Una foto dell'archivio: ingrandibile, con le domande fatte e le risposte.
class ArchivePhotoPage extends StatelessWidget {
  final PhotoArchive archive;
  final LensController lens;
  final ArchivePhoto photo;

  const ArchivePhotoPage(
      {super.key, required this.archive, required this.lens, required this.photo});

  @override
  Widget build(BuildContext context) {
    final file = archive.fileOf(photo);
    void snack(String msg) =>
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));

    return Scaffold(
      appBar: AppBar(title: Text(_date(photo.createdAt))),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          GestureDetector(
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => Scaffold(
                appBar: AppBar(title: Text(_date(photo.createdAt))),
                backgroundColor: Colors.black,
                body: InteractiveViewer(
                  maxScale: 6,
                  child: Center(child: Image.file(file, fit: BoxFit.contain)),
                ),
              ),
            )),
            child: Container(
              color: Colors.black,
              height: 320,
              child: Image.file(file, fit: BoxFit.contain,
                  errorBuilder: (_, __, ___) => const Center(child: Icon(Icons.broken_image))),
            ),
          ),
          const SizedBox(height: 4),
          Text('Tocca la foto per ingrandirla · ${photo.source}'
              '${photo.info.isNotEmpty ? ' · ${photo.info}' : ''}',
              style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                icon: const Icon(Icons.download),
                label: const Text('Salva nel Rullino'),
                onPressed: () async => snack(await _saveToCameraRoll(archive, [photo])),
              ),
              OutlinedButton.icon(
                icon: const Icon(Icons.add_shopping_cart),
                label: const Text('Rifai una domanda'),
                onPressed: () async {
                  final bytes = await file.readAsBytes();
                  await lens.addPhoto(bytes, archiveId: photo.id);
                  if (!context.mounted) return;
                  final messenger = ScaffoldMessenger.of(context);
                  Navigator.of(context).popUntil((r) => r.isFirst);
                  messenger.showSnackBar(const SnackBar(
                      content: Text('Foto nel carrello: scegli il prompt e premi Invia '
                          '(o 2 tap sugli occhiali).')));
                },
              ),
              OutlinedButton.icon(
                icon: const Icon(Icons.delete_outline),
                label: const Text('Elimina'),
                onPressed: () async {
                  if (!await _confirmDelete(context, 1)) return;
                  await archive.delete([photo.id]);
                  if (context.mounted) Navigator.of(context).pop();
                },
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (photo.answers.isEmpty)
            Text('Nessuna domanda fatta su questa foto.',
                style: Theme.of(context).textTheme.bodySmall)
          else
            for (final a in photo.answers.reversed)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('${_date(a.at)} · ${a.prompt}',
                          style: Theme.of(context).textTheme.bodySmall),
                      const SizedBox(height: 6),
                      SelectableText(a.answer),
                    ],
                  ),
                ),
              ),
        ],
      ),
    );
  }
}
