import 'package:flutter/material.dart';

import 'settings.dart';

class SettingsPage extends StatefulWidget {
  final AppSettings settings;
  const SettingsPage({super.key, required this.settings});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  AppSettings get s => widget.settings;

  late final _prompt = TextEditingController(text: s.prompt);
  late final _geminiKey = TextEditingController(text: s.geminiKey);
  late final _claudeKey = TextEditingController(text: s.claudeKey);
  late final _geminiModel = TextEditingController(text: s.geminiModel);
  late final _claudeModel = TextEditingController(text: s.claudeModel);

  @override
  void dispose() {
    for (final c in [_prompt, _geminiKey, _claudeKey, _geminiModel, _claudeModel]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    s.prompt = _prompt.text.trim().isEmpty ? s.prompt : _prompt.text.trim();
    s.geminiKey = _geminiKey.text.trim();
    s.claudeKey = _claudeKey.text.trim();
    s.geminiModel = _geminiModel.text.trim();
    s.claudeModel = _claudeModel.text.trim();
    await s.save();
    if (mounted) Navigator.of(context).pop();
  }

  Widget _section(String title) => Padding(
        padding: const EdgeInsets.fromLTRB(0, 20, 0, 4),
        child: Text(title, style: Theme.of(context).textTheme.titleMedium),
      );

  Widget _slider(String label, double value, double min, double max, int divisions,
      String Function(double) fmt, void Function(double) onChanged) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('$label: ${fmt(value)}'),
        Slider(
          value: value.clamp(min, max).toDouble(),
          min: min,
          max: max,
          divisions: divisions,
          label: fmt(value),
          onChanged: (v) => setState(() => onChanged(v)),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Impostazioni'),
        actions: [TextButton(onPressed: _save, child: const Text('Salva'))],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _section('Prompt'),
          TextField(
            controller: _prompt,
            minLines: 2,
            maxLines: 6,
            decoration: const InputDecoration(border: OutlineInputBorder()),
          ),

          _section('Modello'),
          SegmentedButton<LlmProvider>(
            segments: const [
              ButtonSegment(value: LlmProvider.gemini, label: Text('Gemini')),
              ButtonSegment(value: LlmProvider.claude, label: Text('Claude')),
            ],
            selected: {s.provider},
            onSelectionChanged: (v) => setState(() => s.provider = v.first),
          ),
          const SizedBox(height: 12),
          if (s.provider == LlmProvider.gemini) ...[
            TextField(
              controller: _geminiKey,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Chiave API Gemini'),
            ),
            TextField(
              controller: _geminiModel,
              decoration: const InputDecoration(labelText: 'Nome del modello Gemini'),
            ),
          ] else ...[
            TextField(
              controller: _claudeKey,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Chiave API Claude'),
            ),
            TextField(
              controller: _claudeModel,
              decoration: const InputDecoration(labelText: 'Nome del modello Claude'),
            ),
          ],

          _section('Testo sulla lente'),
          Wrap(
            spacing: 8,
            children: [
              for (final e in textColors.entries)
                ChoiceChip(
                  avatar: CircleAvatar(backgroundColor: Color(e.value), radius: 8),
                  label: Text(e.key),
                  selected: s.colorName == e.key,
                  onSelected: (_) => setState(() => s.colorName = e.key),
                ),
            ],
          ),
          _slider('Intensità del colore', s.colorIntensity, 0.2, 1.0, 16,
              (v) => '${(v * 100).round()}%', (v) => s.colorIntensity = v),
          _slider('Luminosità display', s.brightness.toDouble(), -2, 2, 4,
              (v) => v.round().toString(), (v) => s.brightness = v.round()),
          _slider('Dimensione caratteri', s.fontSize, 16, 64, 24,
              (v) => v.round().toString(), (v) => s.fontSize = v.roundToDouble()),
          _slider('Interlinea', s.lineSpacing, 1.0, 1.6, 12,
              (v) => v.toStringAsFixed(2), (v) => s.lineSpacing = v),

          _section('Spazio occupato'),
          _slider('Larghezza area', s.areaWidth.toDouble(), 160, 640, 60,
              (v) => '${v.round()} px', (v) => s.areaWidth = (v ~/ 8) * 8),
          _slider('Altezza area', s.areaHeight.toDouble(), 80, 400, 40,
              (v) => '${v.round()} px', (v) => s.areaHeight = v.round()),
          _slider('Posizione orizzontale (0 = centrato)', s.posX.toDouble(), 0, 480, 60,
              (v) => v.round() == 0 ? 'centrato' : '${v.round()} px', (v) => s.posX = v.round()),
          _slider('Posizione verticale', s.posY.toDouble(), 1, 320, 40,
              (v) => '${v.round()} px', (v) => s.posY = v.round()),

          _section('Comportamento'),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Modalità documento'),
            subtitle: const Text('Foto 720x720 alla qualità massima (più lenta da trasferire)'),
            value: s.documentMode,
            onChanged: (v) => setState(() => s.documentMode = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Migliora le foto dei documenti'),
            subtitle: const Text('Bianco e nero, più contrasto e nitidezza prima di inviarle all\'AI'),
            value: s.enhancePhotos,
            onChanged: (v) => setState(() => s.enhancePhotos = v),
          ),
          _slider('Luminosità delle foto', s.photoExposure, 0.05, 0.6, 11,
              (v) => v.toStringAsFixed(2), (v) => s.photoExposure = v),
          const Text('Più alto = foto più chiare. Si applica alla prossima connessione '
              '(serve il firmware aggiornato).',
              style: TextStyle(fontSize: 12, color: Colors.white54)),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Pagina intera (2 zone per scatto)'),
            subtitle: const Text('Con un solo gesto fotografa la parte alta e quella bassa '
                'dell\'inquadratura: copre quasi il doppio, così puoi stare più vicino al foglio'),
            value: s.pageScan,
            onChanged: (v) => setState(() => s.pageScan = v),
          ),
          _slider('Scatti per foto (tiene il più nitido)', s.burstCount.toDouble(), 1, 3, 2,
              (v) => v.round() == 1 ? '1 (più veloce)' : '${v.round()}', (v) => s.burstCount = v.round()),
          _slider('Rotazione delle foto degli occhiali', s.photoRotation.toDouble(), 0, 270, 3,
              (v) => '${v.round()}°', (v) => s.photoRotation = v.round()),
          _slider('Spegnimento display in lettura', s.sleepSeconds.toDouble(), 0, 60, 12,
              (v) => v.round() == 0 ? 'mai' : '${v.round()} s', (v) => s.sleepSeconds = v.round()),
          _slider('Finestra per contare i tap', s.tapWindowMs.toDouble(), 200, 700, 10,
              (v) => '${v.round()} ms', (v) => s.tapWindowMs = v.round()),
          const Text('La finestra dei tap si applica alla prossima connessione.',
              style: TextStyle(fontSize: 12, color: Colors.white54)),
          const SizedBox(height: 40),
        ],
      ),
    );
  }
}
