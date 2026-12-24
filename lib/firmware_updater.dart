import 'dart:async';

import 'package:brilliant_ble/brilliant_bluetooth.dart';
import 'package:brilliant_ble/brilliant_connection_state.dart';
import 'package:brilliant_ble/brilliant_device.dart';
import 'package:brilliant_ble/brilliant_dfu_device.dart';
import 'package:brilliant_ble/brilliant_scanned_device.dart';
import 'package:logging/logging.dart';

final _log = Logger('Firmware');

/// Firmware ufficiale Brilliant Labs incluso nell'app (release frame-codebase v25.278.1113).
/// Controllato prima di includerlo: pacchetto solo-applicazione (hw 52, sd_req 0x0123,
/// come tutte le release Frame), hash SHA-256 del .bin uguale a quello nel .dat,
/// firma valida per la chiave pubblica del bootloader Frame.
const kFirmwareVersion = 'v25.278.1113';
const kFirmwareAsset = 'assets/firmware/frame-firmware-v25.278.1113.zip';

/// Trasforma "v24.241.0836" in un numero confrontabile; null se non riconosciuto.
int? firmwareNumber(String? version) {
  final m = RegExp(r'(\d+)\.(\d+)\.(\d+)').firstMatch(version ?? '');
  if (m == null) return null;
  return int.parse(m[1]!) * 10000000 + int.parse(m[2]!) * 10000 + int.parse(m[3]!);
}

/// true se la versione installata è più vecchia di quella inclusa nell'app (o sconosciuta).
bool firmwareNeedsUpdate(String? installed) {
  final current = firmwareNumber(installed);
  return current == null || current < firmwareNumber(kFirmwareVersion)!;
}

class FirmwareStatus {
  final String message;
  final double? progress; // 0..1, null = indeterminato
  final bool done;
  const FirmwareStatus(this.message, {this.progress, this.done = false});
}

/// Aggiornamento del firmware come lo fa Noa (app ufficiale Brilliant):
/// 1. break + frame.update(): gli occhiali si riavviano nel bootloader ("Frame Update");
/// 2. ricerca e collegamento al bootloader (servizio DFU 0xFE59);
/// 3. invio del pacchetto con BrilliantDfuDevice.updateFirmware() dell'SDK.
/// Se qualcosa si interrompe il bootloader resta in attesa di un firmware valido:
/// basta rilanciare l'aggiornamento, che riparte dal punto 2.
class FirmwareUpdater {
  /// [knownId]: occhiali già confermati dall'utente, gli unici che si possono riavviare.
  Stream<FirmwareStatus> run(BrilliantDevice? connected, {required String knownId}) async* {
    if (connected != null && connected.state == BrilliantConnectionState.connected) {
      yield const FirmwareStatus('Metto gli occhiali in modalità aggiornamento…');
      await _enterUpdateMode(connected);
    }

    yield const FirmwareStatus('Cerco gli occhiali in modalità aggiornamento ("Frame Update")…');
    final bootloader = await _findBootloader(connected?.uuid ?? knownId);

    yield const FirmwareStatus('Collegato al bootloader, preparo il trasferimento…', progress: 0);
    final dfu = BrilliantDfuDevice(
      device: bootloader.device,
      state: BrilliantConnectionState.dfuConnected,
    );
    await dfu.connect();

    await for (final percent in dfu.updateFirmware(kFirmwareAsset)) {
      yield FirmwareStatus(
        'Aggiornamento in corso: ${percent.toStringAsFixed(0)}%',
        progress: (percent / 100).clamp(0.0, 1.0).toDouble(),
      );
    }

    // il bootloader si riavvia da solo nel firmware nuovo: chiudiamo il nostro collegamento
    try {
      await dfu.disconnect();
    } catch (_) {}

    yield const FirmwareStatus('Firmware installato. Gli occhiali si riavviano…', progress: 1, done: true);
  }

  Future<void> _enterUpdateMode(BrilliantDevice device) async {
    try {
      await device.sendBreakSignal(); // ferma lo script di Lente AI, altrimenti il comando non viene eseguito
    } catch (e) {
      _log.fine('break: $e');
    }
    await Future.delayed(const Duration(milliseconds: 500));
    await device.sendString('frame.update()', awaitResponse: false);
    // il riavvio nel bootloader richiede un attimo
    await Future.delayed(const Duration(seconds: 2));
  }

  /// Cerca il bootloader per al massimo 60 s. Se trova ancora gli occhiali in modalità
  /// normale (per esempio perché il comando non è arrivato), ripete frame.update() una volta.
  /// La ricerca può trovare anche gli occhiali di altre persone: quelli si lasciano stare.
  Future<BrilliantDevice> _findBootloader(String knownId) async {
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    final asked = <String>{};

    while (DateTime.now().isBefore(deadline)) {
      BrilliantScannedDevice? scanned;
      try {
        scanned = await BrilliantBluetooth.scan().first.timeout(const Duration(seconds: 12));
      } catch (e) {
        _log.fine('ricerca: $e');
        try {
          await BrilliantBluetooth.stopScan();
        } catch (_) {}
        continue;
      }

      BrilliantDevice? device;
      try {
        device = await BrilliantBluetooth.connect(scanned!);
      } catch (e) {
        _log.fine('collegamento: $e');
        await Future.delayed(const Duration(seconds: 1));
        continue;
      }

      final found = device!;
      if (found.state == BrilliantConnectionState.dfuConnected) return found;

      final id = found.uuid;
      if (id != knownId) {
        try {
          await found.disconnect();
        } catch (_) {}
        await Future.delayed(const Duration(seconds: 2));
        continue;
      }
      if (asked.add(id)) {
        await _enterUpdateMode(found);
      } else {
        await Future.delayed(const Duration(seconds: 2));
      }
    }
    throw Exception('occhiali in modalità aggiornamento non trovati entro 60 secondi');
  }
}
