// Codex (OpenAI) — 21.12.2026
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
import 'dart:convert';
import 'package:hiddify/features/diagnostics/app_routes.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hiddify/features/diagnostics/diagnostic_report.dart';
import 'package:hiddify/features/diagnostics/report_page.dart';
import 'package:hiddify/features/diagnostics/connection_page.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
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
    final icons = Platform.environment['MOST_UI_ICONS'];
    if (icons != null)
      await (FontLoader('MaterialIcons')..addFont(File(icons).readAsBytes().then(ByteData.sublistView))).load();
    final font = File(r'C:\Windows\Fonts\segoeui.ttf');
    if (Platform.environment['MOST_UI_CAPTURE_DIR'] != null && await font.exists()) {
      await (FontLoader('MostTest')..addFont(font.readAsBytes().then(ByteData.sublistView))).load();
    }
  });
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

  const profile =
      '{"outbounds":[{"type":"vless","tag":"NL 1","server":"192.0.2.1","server_port":443},{"type":"vless","tag":"KZ 1","server":"192.0.2.2","server_port":443}]}';
  final servers = StrictServerPolicy.catalog(profile);
  Future<ProviderContainer> setup({bool blocked = false, bool off = false}) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWith((ref) async => prefs),
        activeProfileProvider.overrideWith(_Profile.new),
        connectionNotifierProvider.overrideWith(() => _Connection(false)),
        strictServerCatalogProvider.overrideWith((ref) async => servers),
        healthProvider.overrideWith(
          (ref) => Stream.value({
            'stage': off ? 'off' : blocked ? 'blocked' : 'ok',
            if (off) 'active': false,
            if (blocked) ...{'guard': true, 'active': true, 'error': 'start port-busy'},
            'validated': true,
            'transport': 'wifi',
            'uptime': 1654,
            'ms': blocked ? -1 : 92,
            'v4': true,
            'rate': 2401,
            'frequency': 5180,
            'rssi': -57,
            'mtu': 1500,
            'lastChange': 1746000040000,
            'reconnects': 1,
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(sharedPreferencesProvider.future);
    await container.read(activeProfileProvider.future);
    await container.read(connectionNotifierProvider.future);
    return container;
  }

  test('app pins survive rename, fail on missing/ambiguous servers, strict conflict and profile switch', () async {
    final c = await setup();
    final options = c.read(ConfigOptions.singboxConfigOptions).copyWith(enableTun: true, region: 'ru');
    final rules = AppRoutes.read(
      AppRoutes('p', {'org.example.mail': servers.last.identity, 'org.example.maps': servers.first.identity}).encode(),
    );
    String build(String config, {String id = 'p', StrictModeState pin = const StrictModeState()}) =>
        rules.build(config, id, pin, options);
    final raw = jsonDecode(build(profile.replaceFirst('KZ 1', 'KZ 2'))) as Map;
    final route = raw['route'] as Map;
    expect(route['find_process'], true);
    expect(route['final'], 'select');
    final apps = (route['rules'] as List).where((r) => r['package_name'] != null).toList();
    expect(apps.first['outbound'], 'KZ 2');
    expect(apps.last['outbound'], 'NL 1');
    expect(raw['dns']['rules'][0]['server'], 'app-dns-0');
    expect(raw['dns']['servers'][3]['detour'], 'KZ 2');
    expect(raw['inbounds'][0]['type'], 'tun');
    expect(() => build(profile, id: 'different'), throwsStateError);
    expect(() => build(profile.replaceFirst('192.0.2.2', '192.0.2.1')), throwsStateError);
    expect(() => build(profile.replaceFirst('192.0.2.1', '192.0.2.2')), throwsStateError);
    expect(
      () => build(
        profile,
        pin: StrictModeState(enabled: true, identity: servers.first.identity, profileId: 'p'),
      ),
      throwsStateError,
    );
    expect(() => AppRoutes.read('invalid'), throwsFormatException);
    expect(() => AppRoutes.read(AppRoutes('p', {'ru.most.app': 'x'}).encode()), throwsFormatException);
  });
  test('cache repair requires a matching panic and both storage frames', () {
    const failure = 'startmobile panic: invalid page type: 4: 10\nbbolt.(*Cursor).search\ncachefile.LoadBinary';
    expect(HiddifyCoreService.cachePanic(failure), isTrue);
    expect(HiddifyCoreService.cachePanic(failure.replaceAll(' ', '%20')), isTrue);
    for (final error in [null, 'rpc-2', 'timeout', 'invalid page type', failure.split('cachefile').first]) {
      expect(HiddifyCoreService.cachePanic(error), isFalse);
    }
  });
  test('recovery reports include classified startup and failover events only', () {
    final now = DateTime.utc(2026, 1, 1, 12);
    final history = [
      'preflight 5', '#1 route switch', '#1 route confirmed', '#2 route exhausted',
      '#2 start rpc-14', '#2 selector timeout', '#2 service reset', '#3 start rules',
      'cache detected', 'cache isolated', 'cache failed', 'cache repeated', 'cache missing',
      'cache failed personal', '#3 start rpc-14 personal', '#3 route switch personal', 'preflight 12',
    ];
    final report = DiagnosticReport(
      [jsonEncode({'time': now.toIso8601String(), 'event': 'result', 'failure_type': 'InvalidConfig'})],
      {'history': [for (final e in history) '${now.millisecondsSinceEpoch} $e']}, now,
    ).lines(ReportPeriod.all).join('\n');
    for (final e in history.take(13)) {
      expect(report, contains(e));
    }
    expect(report, contains('InvalidConfig'));
    expect(report, isNot(contains('personal')));
    expect(report, isNot(contains('preflight 12')));
  });
  for (final scale in [1.0, 2.0]) {
    testWidgets('preview, copy, save and cancel report $scale', (tester) async {
      tester.view.physicalSize = Size(scale == 1.0 ? 390 : 320, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final now = DateTime.utc(2026, 1, 1, 12);
      final data = DiagnosticReport(
        [],
        {
          'transport': 'wifi',
          'active': false,
          'stage': 'off',
          'history': [
            '${now.subtract(const Duration(minutes: 20)).millisecondsSinceEpoch} network wifi',
            '${now.subtract(const Duration(minutes: 18)).millisecondsSinceEpoch} #1 restart core-4',
            '${now.subtract(const Duration(minutes: 2)).millisecondsSinceEpoch} #2 start HEALTHY 250ms',
          ],
        },
        now,
        version: '1.4.2+14',
        core: '4.1.0',
      );
      String? saved, copied;
      var success = true;
      final channel = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      channel.setMockMethodCallHandler(mostChannel, (call) async {
        expect(call.method, 'most_save_report');
        saved = utf8.decode((call.arguments as Map)['bytes'] as Uint8List);
        return success;
      });
      channel.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() {
        channel.setMockMethodCallHandler(mostChannel, null);
        channel.setMockMethodCallHandler(SystemChannels.platform, null);
      });
      await tester.pumpWidget(
        RepaintBoundary(
          key: const Key('capture'),
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData(useMaterial3: true, colorScheme: MostPalette.darkScheme, fontFamily: 'MostTest'),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
            home: ReportPage(report: data),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await capture(tester, 'report-$scale');
      await tester.tap(find.byType(DropdownButtonFormField<ReportPeriod>));
      await tester.pumpAndSettle();
      await capture(tester, 'period-$scale');
      await tester.tap(find.text('Последний час').last);
      await tester.pumpAndSettle();
      Future<void> tap(String text) async {
        final f = find.text(text);
        await tester.scrollUntilVisible(f, 150, scrollable: find.byType(Scrollable).last);
        await tester.pumpAndSettle();
        await tester.tap(f);
        await tester.pumpAndSettle();
      }

      await tap('Посмотреть отчёт');
      expect(find.textContaining('report'), findsOneWidget);
      await capture(tester, 'preview-$scale');
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tap('Копировать');
      expect(copied, data.lines(ReportPeriod.hour).join('\n'));
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await tap('Сохранить');
      expect(saved, copied);
      expect(find.textContaining('Отчёт сохранён'), findsOneWidget);
      await capture(tester, 'saved-$scale');
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      success = false;
      await tap('Сохранить');
      expect(find.text('Сохранение отменено'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
    testWidgets('guarded startup failure $scale', (tester) async {
      tester.view.physicalSize = Size(scale == 1.0 ? 390 : 320, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final c = await setup(blocked: true);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(useMaterial3: true, colorScheme: MostPalette.darkScheme, fontFamily: 'MostTest'),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const RepaintBoundary(key: Key('capture'), child: ConnectionPage(server: 'Автовыбор')),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('Интернет приостановлен'), findsOneWidget);
      expect(find.textContaining('локальный порт занят'), findsOneWidget);
      expect(find.text('VPN включён'), findsNothing);
      await capture(tester, 'blocked-$scale');
      await tester.tap(find.byIcon(Icons.shield_outlined));
      await tester.pumpAndSettle();
      expect(tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'Восстановить работу VPN')).onPressed, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('manual cache repair, cancellation and result $scale', (tester) async {
      tester.view.physicalSize = Size(scale == 1.0 ? 390 : 320, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final c = await setup(off: true);
      var repairs = 0;
      final channel = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      channel.setMockMethodCallHandler(mostChannel, (call) async {
        expect(call.method, 'most_repair_cache');
        expect(call.arguments, isNull);
        repairs++;
        return 'isolated';
      });
      addTearDown(() => channel.setMockMethodCallHandler(mostChannel, null));
      await tester.pumpWidget(RepaintBoundary(
        key: const Key('capture'),
        child: UncontrolledProviderScope(
          container: c,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData(useMaterial3: true, colorScheme: MostPalette.darkScheme, fontFamily: 'MostTest'),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
            home: const ConnectionPage(server: 'Автовыбор'),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.shield_outlined));
      await tester.pumpAndSettle();
      final repair = find.text('Восстановить работу VPN');
      expect(repair, findsOneWidget);
      // The headless font can push the button below the fold at 200%.
      if (repair.hitTestable().evaluate().isEmpty) {
        await Scrollable.ensureVisible(tester.element(repair), alignment: 0.5);
        await tester.pumpAndSettle();
      }
      expect(repair.hitTestable(), findsOneWidget);
      await capture(tester, 'repair-$scale');
      for (final choice in ['Отмена', 'Сбросить']) {
        expect(repairs, 0);
        await tester.tap(repair);
        await tester.pumpAndSettle();
        await capture(tester, 'confirm-$scale');
        await tester.tap(find.text(choice));
        await tester.pumpAndSettle();
      }
      expect(repairs, 1);
      expect(find.textContaining('Старый кэш сохранён'), findsOneWidget);
      await capture(tester, 'result-$scale');
      expect(tester.takeException(), isNull);
    });

    testWidgets('status, app assignment and protection $scale', (tester) async {
      tester.view.physicalSize = Size(scale == 1.0 ? 390 : 320, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final c = await setup();
      final channel = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      channel.setMockMethodCallHandler(
        mostChannel,
        (call) async => jsonEncode([
          {'name': 'Почта', 'package-name': 'org.example.mail'},
          {'name': 'Карты', 'package-name': 'org.example.maps'},
        ]),
      );
      addTearDown(() => channel.setMockMethodCallHandler(mostChannel, null));
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData(useMaterial3: true, colorScheme: MostPalette.darkScheme, fontFamily: 'MostTest'),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
            home: const RepaintBoundary(
              key: Key('capture'),
              child: ConnectionPage(server: 'Автовыбор'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('VPN включён'), findsOneWidget);
      await capture(tester, 'health-$scale');
      await tester.tap(find.byIcon(Icons.apps_rounded));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('Почта'), 200, scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Почта'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('KZ 1'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('KZ 1'));
      await tester.pumpAndSettle();
      final stored = c.read(sharedPreferencesProvider).requireValue.getString(AppRoutes.key);
      expect(AppRoutes.read(stored).pins['org.example.mail'], servers.last.identity);
      await capture(tester, 'routes-$scale');
      await tester.tap(find.byIcon(Icons.shield_outlined));
      await tester.pumpAndSettle();
      await capture(tester, 'shield-$scale');
      expect(tester.takeException(), isNull);
    });
  }
}
