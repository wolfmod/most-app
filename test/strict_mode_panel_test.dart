// Codex (OpenAI) — 12.11.2026
// Headless widget checks. All connection/profile data is fake; no VPN/core starts.
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/core/theme/most_palette.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/strict_mode/strict_mode_panel.dart';
import 'package:hiddify/features/strict_mode/strict_mode_provider.dart';
import 'package:hiddify/features/strict_mode/strict_server_policy.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Connection extends ConnectionNotifier {
  _Connection(this.connected);
  final bool connected;
  @override
  Stream<ConnectionStatus> build() => Stream.value(connected ? const Connected() : const Disconnected());
}

class _Profile extends ActiveProfile {
  @override
  Stream<ProfileEntity?> build() => Stream.value(
    ProfileEntity.local(id: 'test-profile', active: true, name: 'Тестовый профиль', lastUpdate: DateTime(2026, 11, 12)),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    // Local visual captures use a real Cyrillic font if present; no font downloads.
    final font = File(r'C:\Windows\Fonts\segoeui.ttf');
    if (await font.exists()) {
      await (FontLoader('MostTest')..addFont(font.readAsBytes().then(ByteData.sublistView))).load();
    }
  });
  final choices = [StrictServerChoice(identity: 'test-identity', label: 'KZ-1 Казахстан', outbound: const {})];

  Future<ProviderContainer> render(
    WidgetTester tester, {
    required bool dark,
    required bool strict,
    bool connected = false,
    double textScale = 1,
    Size size = const Size(375, 812),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({
      StrictModeNotifier.storageKey: StrictModeState(
        enabled: strict,
        profileId: 'test-profile',
        identity: 'test-identity',
        label: 'KZ-1 Казахстан',
      ).encode(),
    });
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWith((ref) async => prefs),
        connectionNotifierProvider.overrideWith(() => _Connection(connected)),
        activeProfileProvider.overrideWith(_Profile.new),
        strictServerCatalogProvider.overrideWith((ref) async => choices),
      ],
    );
    await container.read(sharedPreferencesProvider.future);
    await container.read(connectionNotifierProvider.future);
    await container.read(activeProfileProvider.future);
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: ThemeData(
            useMaterial3: true,
            colorScheme: dark ? MostPalette.darkScheme : MostPalette.lightScheme,
            fontFamily: 'MostTest',
          ),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: Scaffold(
            body: SafeArea(
              child: LayoutBuilder(
                builder: (context, constraints) => SingleChildScrollView(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: constraints.maxHeight),
                    child: IntrinsicHeight(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            const Text('Most · проверка интерфейса'),
                            const Spacer(),
                            RepaintBoundary(key: const Key('capture'), child: const StrictModePanel()),
                            const SizedBox(height: 16),
                            FilledButton(onPressed: () {}, child: const Text('Подключить')),
                            const Spacer(),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  Future<void> capture(WidgetTester tester, String name) async {
    final directory = Platform.environment['MOST_UI_CAPTURE_DIR'];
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

  testWidgets('light/off: status, offline picker, no overflow', (tester) async {
    await render(tester, dark: false, strict: false);
    expect(find.text('Строгий режим'), findsOneWidget);
    expect(find.text('Автоматический выбор серверов'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await capture(tester, 'strict-off-light');
    await tester.tap(find.text('Выбрать сервер'));
    await tester.pumpAndSettle();
    expect(find.text('Сервер строгого режима'), findsOneWidget);
    expect(find.text('KZ-1 Казахстан'), findsOneWidget);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
  });
  testWidgets('dark/on: fixed server and connected mutation disabled', (tester) async {
    await render(tester, dark: true, strict: true, connected: true);
    expect(find.text('KZ-1 Казахстан'), findsOneWidget);
    expect(tester.widget<Switch>(find.byType(Switch)).onChanged, isNull);
    expect(find.text('Сначала отключите VPN'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await capture(tester, 'strict-on-dark');
  });
  testWidgets('large font and short landscape remain scrollable', (tester) async {
    await render(tester, dark: true, strict: true, textScale: 2, size: const Size(812, 375));
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('Выбрать сервер'));
    expect(tester.takeException(), isNull);
  });
}
