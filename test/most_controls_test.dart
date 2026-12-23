// Codex (OpenAI) — 23.12.2026
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/core/theme/most_palette.dart';
import 'package:hiddify/features/app_update/data/self_update_service.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/diagnostics/connection_page.dart';
import 'package:hiddify/features/home/widget/home_page.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/active/active_proxy_notifier.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_page.dart';
import 'package:hiddify/features/strict_mode/strict_mode_provider.dart';
import 'package:hiddify/gen/translations_ru.g.dart' as ru;
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart' show OutboundGroup, OutboundInfo;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Proxy extends ActiveProxyNotifier {
  @override
  Stream<OutboundInfo> build() => Stream.value(OutboundInfo(tagDisplay: 'balance → round-robin', urlTestDelay: 98));
}

class _Groups extends ProxiesOverviewNotifier {
  @override
  Stream<OutboundGroup?> build() => Stream.value(null);
}

class _Update extends SelfUpdateService {
  @override
  Future<AvailableUpdate?> checkDaily() async => null;
}

class _Connection extends ConnectionNotifier {
  _Connection(this.connected);
  bool connected;
  int calls = 0;
  final complete = Completer<void>();
  @override
  Stream<ConnectionStatus> build() => Stream.value(connected ? const Connected() : const Disconnected());
  @override
  Future<void> toggleConnection() async {
    calls++;
    await complete.future;
    connected = !connected;
    state = AsyncData(connected ? const Connected() : const Disconnected());
  }

  @override
  Future<void> stopNativeSession() async {
    calls++;
    await complete.future;
    connected = false;
    state = const AsyncData(Disconnected());
  }
}

class _Profile extends ActiveProfile {
  @override
  Stream<ProfileEntity?> build() => Stream.value(
    ProfileEntity.local(id: 'test-profile', active: true, name: 'Тестовый профиль', lastUpdate: DateTime(2026, 11, 12)),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final directory = Platform.environment['MOST_UI_CAPTURE_DIR'];
  setUpAll(() async {
    for (final name in ['MaterialIcons', 'MostTest']) {
      final path = Platform.environment[name == 'MostTest' ? 'MOST_TEST_FONT' : 'MOST_UI_ICONS'];
      if (path != null) await (FontLoader(name)..addFont(File(path).readAsBytes().then(ByteData.sublistView))).load();
    }
  });
  Future<void> capture(WidgetTester tester, String name) async {
    if (directory == null) return;
    await tester.runAsync(() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const Key('capture')));
      final image = await boundary.toImage();
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(directory).create(recursive: true);
      await File('$directory/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    });
  }

  for (final stage in ['off', 'ok', 'blocked', 'proxy', 'failure']) {
    testWidgets('Most controls $stage', (tester) async {
      tester.view.physicalSize = const Size(390, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final model = _Connection(stage == 'ok');
      final blocked = stage == 'blocked' || stage == 'proxy';
      final container = ProviderContainer(
        overrides: [
          translationsProvider.overrideWith((ref) => Future.value(ru.TranslationsRu())),
          sharedPreferencesProvider.overrideWith((ref) => Future.value(prefs)),
          activeProxyNotifierProvider.overrideWith(_Proxy.new),
          proxiesOverviewNotifierProvider.overrideWith(_Groups.new),
          selfUpdateServiceProvider.overrideWith(_Update.new),
          activeProfileProvider.overrideWith(_Profile.new),
          strictServerCatalogProvider.overrideWith((ref) => Future.value([])),
          connectionNotifierProvider.overrideWith(() => model),
          healthProvider.overrideWith(
            (ref) => Stream.value({
              'active': model.connected || (blocked && !model.complete.isCompleted),
              'stage': blocked
                  ? 'blocked'
                  : model.connected
                  ? 'ok'
                  : 'off',
              'guard': blocked,
              'ready': true,
            }),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(translationsProvider.future);
      await container.read(sharedPreferencesProvider.future);
      await container.read(activeProfileProvider.future);
      await container.read(connectionNotifierProvider.future);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: RepaintBoundary(
            key: const Key('capture'),
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: ThemeData(useMaterial3: true, colorScheme: MostPalette.darkScheme, fontFamily: 'MostTest'),
              home: stage == 'proxy' ? const ProxiesOverviewPage() : const HomePage(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      if (directory != null) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 240)));
        await tester.pumpAndSettle();
      }
      await capture(tester, stage);
      if (stage == 'proxy') {
        expect(find.text('Интернет приостановлен'), findsOneWidget);
        expect(find.text('Служба не запущена'), findsNothing);
        expect(find.byType(FloatingActionButton), findsNothing);
        return;
      }
      final start = stage == 'off' || stage == 'failure';
      final label = find.text(start ? 'Подключить' : 'Отключить');
      await tester.ensureVisible(label);
      await tester.pumpAndSettle();
      final at = tester.getCenter(label);
      await tester.tapAt(at);
      await tester.tapAt(at);
      await tester.pump();
      expect(find.text(start ? 'Подключаем…' : 'Отключаем…'), findsNWidgets(2));
      expect(model.calls, 1);
      await tester.pump(const Duration(milliseconds: 300));
      await capture(tester, '$stage-pending');
      await tester.tapAt(at);
      expect(model.calls, 1);
      if (stage == 'failure') {
        model.complete.completeError(Exception('test'));
        await tester.pumpAndSettle();
        expect(find.text('Подключить'), findsOneWidget);
        expect(find.text('Не удалось выполнить команду VPN'), findsOneWidget);
        expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Подключить')).onPressed, isNotNull);
        return;
      }
      model.complete.complete();
      await tester.pumpAndSettle();
      expect(find.text(start ? 'Отключить' : 'Подключить'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
