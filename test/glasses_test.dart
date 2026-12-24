// L-01 e L-04 di SECURITY-REVIEW.md, provati con occhiali simulati.
// ignore_for_file: depend_on_referenced_packages
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lente_ai/firmware_updater.dart';
import 'package:lente_ai/main.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_glasses.dart';

/// Nei test l'archivio non deve toccare i Documenti del computer.
class _NoFolders extends PathProviderPlatform {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final glasses = FakeGlasses();
  FlutterBluePlusPlatform.instance = glasses;
  PathProviderPlatform.instance = _NoFolders();

  group('L-01: avvio dell\'app', () {
    // tempo vero, non simulato: l'SDK usa attese e code condivise tra un test e l'altro
    Future<void> wait(WidgetTester tester, int ms) async {
      for (var t = 0; t < ms; t += 50) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await tester.pump();
      }
    }

    Future<HomePageState> start(WidgetTester tester, {required String nearby, String known = ''}) async {
      SharedPreferences.setMockInitialValues(
          {'lente_ai_settings': '{"version":3,"glassesId":"$known"}'});
      FlutterSecureStorage.setMockInitialValues({});
      glasses.reset(nearby);
      await tester.pumpWidget(LenteApp(key: UniqueKey()));
      await wait(tester, 1000);
      return tester.state<HomePageState>(find.byType(HomePage));
    }

    testWidgets('occhiali mai visti: chiede, e con "Non collegare" non si collega', (tester) => tester.runAsync(() async {
      final home = await start(tester, nearby: 'ESTRANEO-1');
      expect(find.text('Sono i tuoi occhiali?'), findsOneWidget);
      expect(glasses.connections, isEmpty);
      await tester.tap(find.text('Non collegare'));
      await wait(tester, 3000);
      expect(glasses.connections, isEmpty);
      expect(home.settings.glassesId, isEmpty);
    }));

    testWidgets('con "Collega" si collega e li ricorda', (tester) => tester.runAsync(() async {
      final home = await start(tester, nearby: 'MIEI-1');
      await tester.tap(find.text('Collega'));
      await wait(tester, 3000);
      expect(glasses.connections, contains('MIEI-1'));
      expect(home.settings.glassesId, 'MIEI-1');
    }));

    testWidgets('occhiali già confermati: si collega senza chiedere', (tester) => tester.runAsync(() async {
      await start(tester, nearby: 'MIEI-2', known: 'MIEI-2');
      expect(find.text('Sono i tuoi occhiali?'), findsNothing);
      expect(glasses.connections, contains('MIEI-2'));
      await wait(tester, 3000);
    }));

    testWidgets('occhiali diversi dai soliti: chiede di nuovo', (tester) => tester.runAsync(() async {
      await start(tester, nearby: 'ESTRANEO-2', known: 'MIEI-2');
      expect(find.textContaining('non sono quelli usati finora'), findsOneWidget);
      expect(glasses.connections, isEmpty);
      await tester.tap(find.text('Non collegare'));
      await wait(tester, 3000);
    }));
  });

  group('L-04: aggiornamento firmware', () {
    Future<void> search(String nearby, String known) async {
      glasses.reset(nearby);
      final sub = FirmwareUpdater().run(null, knownId: known).listen((_) {}, onError: (_) {});
      await Future<void>.delayed(const Duration(seconds: 4));
      unawaited(sub.cancel());
    }

    // per primo: una ricerca dura 60 s e proseguirebbe durante il test successivo
    test('quelli confermati vengono riavviati', () async {
      await search('MIEI-4', 'MIEI-4');
      expect(glasses.commands.join(), contains('frame.update()'));
    });

    test('gli occhiali di un altro non vengono riavviati', () async {
      await search('ESTRANEO-3', 'MIEI-3');
      expect(glasses.connections, isNotEmpty); // li ha trovati, e li ha lasciati stare
      expect(glasses.commands, isEmpty);
    });
  });
}
