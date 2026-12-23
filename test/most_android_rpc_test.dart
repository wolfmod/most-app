// Codex (OpenAI) — 24.12.2026
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/core_interface/android_rpc.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hiddify/singbox/model/core_status.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Server extends CoreServiceBase {
  final changes = StreamController<CoreInfoResponse>.broadcast();
  final calls = <String>[];
  CoreStates state = CoreStates.STOPPED;
  GrpcError? failure;
  GrpcError? startFailure;
  String? settings;
  late Server server;

  Future<void> listen([int port = 0]) async {
    server = Server.create(services: [this]);
    await server.serve(address: InternetAddress.loopbackIPv4, port: port);
  }

  @override
  Future<CoreInfoResponse> changeHiddifySettings(ServiceCall call, ChangeHiddifySettingsRequest request) async {
    calls.add('settings');
    if (failure != null) throw failure!;
    settings = request.hiddifySettingsJson;
    return CoreInfoResponse(messageType: MessageType.EMPTY);
  }

  @override
  Future<CoreInfoResponse> start(ServiceCall call, StartRequest request) async {
    calls.add('start');
    if (startFailure != null) throw startFailure!;
    state = CoreStates.STARTED;
    final event = CoreInfoResponse(coreState: state, messageType: MessageType.EMPTY);
    changes.add(event);
    return event;
  }

  @override
  Stream<CoreInfoResponse> coreInfoListener(ServiceCall call, Empty request) async* {
    yield CoreInfoResponse(coreState: state, messageType: MessageType.EMPTY);
    yield* changes.stream;
  }

  @override
  Stream<LogMessage> logListener(ServiceCall call, LogRequest request) => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Mobile extends CoreInterface {
  @override
  bool get android => true;
  final front = _Server();
  late AndroidRpc fg;
  late AndroidRpc bg;
  _Server? back;
  GrpcError? failure;
  GrpcError? startFailure;
  int launches = 0;
  int rotations = 0;

  Future<void> open() async {
    await front.listen();
    fg = AndroidRpc(front.server.port!, const ChannelCredentials.insecure());
    fgClient = await fg.replace();
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    bg = AndroidRpc(socket.port, const ChannelCredentials.insecure());
    await socket.close();
    bgClient = await bg.replace();
    await bg.close(); // The previous VPN server no longer exists.
  }

  @override
  Future<bool> isActiveBg() async => back != null;

  @override
  Future<void> renewBackground() async {
    rotations++;
    bgClient = await bg.replace();
  }

  @override
  Future<CoreStatus> setupBackground(String path, String name) async {
    launches++;
    back = _Server()
      ..failure = failure
      ..startFailure = startFailure;
    await back!.listen(bg.port);
    await renewBackground();
    return const CoreStatus.started();
  }

  @override
  Future<bool> stop() async {
    await bg.close();
    await back?.server.shutdown();
    await back?.changes.close();
    back = null;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Mobile core;
  late HiddifyCoreService service;
  late ProviderContainer container;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    core = _Mobile();
    await core.open();
    container = ProviderContainer(overrides: [sharedPreferencesProvider.overrideWith((ref) async => prefs)]);
    await container.read(sharedPreferencesProvider.future);
    service = container.read(Provider((ref) => HiddifyCoreService(ref, interface: core)));
  });
  tearDown(() async {
    await service.stop().run();
    await core.fg.close();
    await core.front.server.shutdown();
    container.dispose();
  });

  test('stopped server is never used for preflight, five fresh sessions on the same port', () async {
    final settings = container.read(ConfigOptions.singboxConfigOptions);
    for (var i = 0; i < 5; i++) {
      final options = settings.copyWith(mixedPort: 25000 + i);
      expect((await service.changeOptions(options).run()).isRight(), isTrue);
      expect(core.back, isNull);
      expect((await service.start('example', 'test', false, settings: options).run()).isRight(), isTrue);
      await service.watchStatus().firstWhere((s) => s is CoreStarted).timeout(const Duration(seconds: 2));
      expect(core.back!.calls, ['settings', 'start']);
      expect(core.back!.settings, core.front.settings);
      expect((await service.stop().run()).isRight(), isTrue);
      expect(service.currentState, isA<CoreStopped>());
    }
    expect(core.launches, 5);
    expect(core.rotations, 5);
  });

  test('rebind after native recovery without another Start', () async {
    final options = container.read(ConfigOptions.singboxConfigOptions);
    await service.start('example', 'test', false, settings: options).run();
    await core.bg.close();
    await core.back!.changes.close();
    await core.back!.server.shutdown();
    core.back = _Server()..state = CoreStates.STARTED;
    await core.back!.listen(core.bg.port);
    service.recoveringStart = true;
    service.statusController.add(service.currentState = const CoreStatus.starting());
    await Future.wait([service.syncAndroidStatus(), service.syncAndroidStatus()]);
    await service.watchStatus().firstWhere((s) => s is CoreStarted).timeout(const Duration(seconds: 2));
    expect(core.back!.calls, isEmpty);
    expect(core.rotations, 2);
    expect(core.launches, 1);
  });

  test('verified recovery rebinding is idempotent even while an old listener remains', () async {
    final options = container.read(ConfigOptions.singboxConfigOptions);
    await service.start('example', 'test', false, settings: options).run();
    await service.watchStatus().firstWhere((s) => s is CoreStarted).timeout(const Duration(seconds: 2));
    for (final count in [0, 1, 1, 1, 2, 2]) {
      await service.syncAndroidStatus(session: 1, reconnects: count);
      expect(core.rotations, 1 + count);
    }
    expect(core.back!.calls, ['settings', 'start']);
  });

  test('pause and resume are ordered, a failed close does not poison later calls', () async {
    final queue = AndroidRpcQueue();
    final gate = Completer<void>();
    final events = <String>[];
    final first = queue.run(() async {
      await gate.future;
      events.add('close');
      throw const GrpcError.unavailable();
    });
    final second = queue.run(() async {
      events.add('resume');
    });
    gate.complete();
    await expectLater(first, throwsA(isA<GrpcError>()));
    await second;
    expect(events, ['close', 'resume']);
  });

  test('transport failure is retried once for settings only', () async {
    const broken = GrpcError.unknown('HTTP/2 error: Connection is being forcefully terminated.');
    for (final error in [broken, const GrpcError.unavailable(), const GrpcError.unknown('profile error')]) {
      core.front.failure = error;
      core.front.calls.clear();
      var retries = 0;
      final result = AndroidRpc.configure(core.fgClient, '{}', () async {
        retries++;
        core.front.failure = null;
        return core.fgClient = await core.fg.replace();
      });
      if (error.message == 'profile error') {
        await expectLater(result, throwsA(isA<GrpcError>()));
        expect(retries, 0);
      } else {
        expect(await result, isTrue);
        expect(retries, 1);
      }
    }
    core.startFailure = broken;
    final options = container.read(ConfigOptions.singboxConfigOptions);
    expect((await service.start('example', 'test', false, settings: options).run()).isLeft(), isTrue);
    expect(core.back!.calls, ['settings', 'start']);
  });

  test('settings failure releases the service and never launches a default config', () async {
    core.failure = const GrpcError.unavailable();
    final options = container.read(ConfigOptions.singboxConfigOptions);
    expect((await service.start('example', 'test', false, settings: options).run()).isLeft(), isTrue);
    expect(core.rotations, 2);
    expect(core.back, isNull);
    expect(service.currentState, isA<CoreStopped>());
  });
}
