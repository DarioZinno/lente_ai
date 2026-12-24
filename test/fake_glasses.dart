// Occhiali Frame simulati: sostituiscono il Bluetooth nei test e annotano cosa fa l'app.
// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:convert';

import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';

final _service = Guid('7a230001-5475-a6a4-654c-8431f6ad49c4');
final _tx = Guid('7a230002-5475-a6a4-654c-8431f6ad49c4');
final _rx = Guid('7a230003-5475-a6a4-654c-8431f6ad49c4');

final class FakeGlasses extends FlutterBluePlusPlatform {
  /// Gli unici occhiali nelle vicinanze.
  DeviceIdentifier id = const DeviceIdentifier('');

  /// Collegamenti chiesti dall'app e comandi ricevuti.
  final List<String> connections = [];
  final List<String> commands = [];

  void reset(String newId) {
    id = DeviceIdentifier(newId);
    connections.clear();
    commands.clear();
  }

  final _scan = StreamController<BmScanResponse>.broadcast();
  final _state = StreamController<BmConnectionStateResponse>.broadcast();
  final _services = StreamController<BmDiscoverServicesResult>.broadcast();
  final _written = StreamController<BmCharacteristicData>.broadcast();
  final _received = StreamController<BmCharacteristicData>.broadcast();
  final _mtu = StreamController<BmMtuChangedResponse>.broadcast();
  final _descriptor = StreamController<BmDescriptorData>.broadcast();

  @override
  Stream<BmScanResponse> get onScanResponse => _scan.stream;
  @override
  Stream<BmConnectionStateResponse> get onConnectionStateChanged => _state.stream;
  @override
  Stream<BmDiscoverServicesResult> get onDiscoveredServices => _services.stream;
  @override
  Stream<BmCharacteristicData> get onCharacteristicWritten => _written.stream;
  @override
  Stream<BmCharacteristicData> get onCharacteristicReceived => _received.stream;

  @override
  Stream<BmMtuChangedResponse> get onMtuChanged => _mtu.stream;
  @override
  Stream<BmDescriptorData> get onDescriptorWritten => _descriptor.stream;

  @override
  Future<BmBluetoothAdapterState> getAdapterState(BmBluetoothAdapterStateRequest request) async =>
      BmBluetoothAdapterState(adapterState: BmAdapterStateEnum.on);

  @override
  Future<bool> startScan(BmScanSettings request) async {
    Timer(const Duration(milliseconds: 20), () {
      _scan.add(BmScanResponse(
        advertisements: [
          BmScanAdvertisement(
            remoteId: id,
            platformName: 'Frame 01',
            advName: 'Frame 01',
            connectable: true,
            txPowerLevel: null,
            appearance: null,
            manufacturerData: const {},
            serviceData: const {},
            serviceUuids: [_service],
            rssi: -40,
          ),
        ],
        success: true,
        errorCode: 0,
        errorString: '',
      ));
    });
    return true;
  }

  @override
  Future<bool> stopScan(BmStopScanRequest request) async => true;

  void _setState(DeviceIdentifier device, BmConnectionStateEnum state) =>
      Timer.run(() => _state.add(BmConnectionStateResponse(
            remoteId: device,
            connectionState: state,
            disconnectReasonCode: null,
            disconnectReasonString: null,
          )));

  @override
  Future<bool> connect(BmConnectRequest request) async {
    connections.add(request.remoteId.str);
    _setState(request.remoteId, BmConnectionStateEnum.connected);
    Timer.run(() => _mtu.add(BmMtuChangedResponse(remoteId: request.remoteId, mtu: 247)));
    return true;
  }

  @override
  Future<bool> disconnect(BmDisconnectRequest request) async {
    _setState(request.remoteId, BmConnectionStateEnum.disconnected);
    return true;
  }

  @override
  Future<bool> discoverServices(BmDiscoverServicesRequest request) async {
    BmBluetoothCharacteristic characteristic(Guid uuid) => BmBluetoothCharacteristic(
          remoteId: request.remoteId,
          primaryServiceUuid: null,
          serviceUuid: _service,
          characteristicUuid: uuid,
          instanceId: 0,
          descriptors: [],
          properties: BmCharacteristicProperties(
            broadcast: false,
            read: true,
            writeWithoutResponse: true,
            write: true,
            notify: true,
            indicate: false,
            authenticatedSignedWrites: false,
            extendedProperties: false,
            notifyEncryptionRequired: false,
            indicateEncryptionRequired: false,
          ),
        );
    Timer.run(() => _services.add(BmDiscoverServicesResult(
          remoteId: request.remoteId,
          services: [
            BmBluetoothService(
              remoteId: request.remoteId,
              primaryServiceUuid: null,
              serviceUuid: _service,
              characteristics: [characteristic(_tx), characteristic(_rx)],
            ),
          ],
          success: true,
          errorCode: 0,
          errorString: '',
        )));
    return true;
  }

  @override
  Future<bool> writeCharacteristic(BmWriteCharacteristicRequest request) async {
    final text = utf8.decode(request.value, allowMalformed: true);
    commands.add(text);
    BmCharacteristicData data(Guid uuid, List<int> value) => BmCharacteristicData(
          remoteId: request.remoteId,
          primaryServiceUuid: null,
          serviceUuid: _service,
          characteristicUuid: uuid,
          instanceId: 0,
          value: value,
          success: true,
          errorCode: 0,
          errorString: '',
        );
    Timer.run(() => _written.add(data(_tx, request.value)));
    // gli occhiali rispondono a ogni print(...)
    if (text.contains('print(')) {
      Timer(const Duration(milliseconds: 5), () => _received.add(data(_rx, utf8.encode('0'))));
    }
    return true;
  }
}
