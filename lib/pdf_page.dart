import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import 'llm_client.dart';
import 'pdf_library.dart';
import 'settings.dart';

/// PDF di riferimento: si caricano dal telefono (app File) e restano nell'app.
/// Quelli attivi vengono mandati all'AI insieme alle foto, che risponde basandosi su di essi.
class PdfPage extends StatefulWidget {
  final PdfLibrary library;
  final AppSettings settings;

  const PdfPage({super.key, required this.library, required this.settings});

  @override
  State<PdfPage> createState() => _PdfPageState();
}

class _PdfPageState extends State<PdfPage> {
  bool _adding = false;

  PdfLibrary get lib => widget.library;

  @override
  void initState() {
    super.initState();
    lib.addListener(_changed);
  }

  @override
  void dispose() {
    lib.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  static String _mb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  Future<void> _add() async {
    const pdfType = XTypeGroup(
      label: 'PDF',
      extensions: <String>['pdf'],
      uniformTypeIdentifiers: <String>['com.adobe.pdf'],
    );
    setState(() => _adding = true);
    try {
      final files = await openFiles(acceptedTypeGroups: const <XTypeGroup>[pdfType]);
      var added = 0;
      for (final f in files) {
        try {
          await lib.add(f.name, await f.readAsBytes());
          added++;
        } catch (e) {
          _snack('"${f.name}" non aggiunto: $e');
        }
      }
      if (added > 0) _snack(added == 1 ? 'PDF aggiunto e attivo' : '$added PDF aggiunti e attivi');
    } catch (e) {
      _snack('Impossibile aprire i file: $e');
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  Future<void> _remove(PdfDoc d) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Togliere il PDF?'),
        content: Text('"${d.name}" viene cancellato dall\'app (il file originale nel telefono resta).'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Annulla')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Togli')),
        ],
      ),
    );
    if (ok != true) return;
    final uploaded = d.geminiFresh ? d.geminiUri : null;
    await lib.remove(d);
    if (uploaded == null) return;
    try {
      await LlmClient.deleteGeminiFile(widget.settings, uploaded);
    } catch (_) {
      _snack('PDF tolto dall\'app. La copia su Gemini non è stata cancellata: scade entro 48 ore.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final small = Theme.of(context).textTheme.bodySmall;
    final active = lib.activeDocs;
    final gemini = widget.settings.provider == LlmProvider.gemini;
    return Scaffold(
      appBar: AppBar(title: const Text('PDF di riferimento')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _adding ? null : _add,
        icon: _adding
            ? const SizedBox(
                width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.add),
        label: const Text('Aggiungi PDF'),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                      active.isEmpty
                          ? 'Nessun PDF attivo: l\'AI risponde solo guardando le foto.'
                          : '${active.length} PDF attivi (${_mb(lib.activeBytes)}): l\'AI li legge a ogni '
                              'domanda e risponde basandosi su di essi, indicando la fonte.',
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  Text(
                      'I PDF attivi vengono inviati all\'AI scelta; agli occhiali arriva solo la risposta. '
                      'Non vengono usati per la sola trascrizione ("Trascrivi"). '
                      'Più pagine attive = risposta un po\' più lenta e più costosa: attiva solo '
                      'quelli che servono.',
                      style: small),
                  const SizedBox(height: 6),
                  Text(
                      gemini
                          ? 'Gemini: fino a 1.000 pagine in tutto. Ogni PDF si carica una volta e vale '
                              '48 ore. Con il piano gratuito Google può usare i contenuti per migliorare '
                              'i suoi prodotti: per documenti personali usa il piano a pagamento.'
                          : 'Claude: al massimo 100 pagine in tutto per domanda; i PDF lunghi costano molto.',
                      style: small),
                  if (gemini && lib.activeBytes > 50 * 1024 * 1024)
                    const Padding(
                      padding: EdgeInsets.only(top: 6),
                      child: Text('Attenzione: oltre 50 MB per PDF Gemini non li accetta.',
                          style: TextStyle(color: Colors.orangeAccent)),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          if (lib.docs.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text('Premi "Aggiungi PDF" e scegli i file dall\'app File del telefono.',
                  textAlign: TextAlign.center),
            ),
          for (final d in lib.docs)
            Card(
              child: SwitchListTile(
                value: d.active,
                onChanged: (v) => lib.setActive(d, v),
                title: Text(d.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                subtitle: Text('${_mb(d.size)} · ${d.active ? 'attivo' : 'non usato'}'),
                secondary: IconButton(
                  icon: const Icon(Icons.delete_outline),
                  tooltip: 'Togli',
                  onPressed: () => _remove(d),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
