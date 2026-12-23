import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/services.dart' show MethodChannel;
import 'package:fpdart/fpdart.dart';
import 'package:grpc/grpc.dart';
import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/features/connection/model/connection_failure.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/core_interface/android_rpc.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface.dart';
import 'package:hiddify/hiddifycore/init_signal.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hiddify/features/log/model/log_level.dart' as config_log_level;
import 'package:hiddify/singbox/model/core_status.dart';
import 'package:hiddify/singbox/model/warp_account.dart';

import 'package:hiddify/hiddifycore/core_interface/core_interface_wrapper_stub.dart'
    if (dart.library.io) 'package:hiddify/hiddifycore/core_interface/core_interface_wrapper.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hiddify/utils/platform_utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:loggy/loggy.dart' as loggyl;
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:rxdart/rxdart.dart';

class HiddifyCoreService with InfraLogger {
  HiddifyCoreService(this.ref, {CoreInterface? interface}) : core = interface ?? getCoreInterface();
  final Ref ref;

  // CoreHiddifyCoreService() {}
  final CoreInterface core;
  final _frontQueue = AndroidRpcQueue();
  final _backQueue = AndroidRpcQueue();
  bool _stopping = false;
  bool _frontClosed = false;
  (int, int)? _verifiedSession;

  Future<void> _openFront() async {
    await stopListenSingle('fg');
    final response = await core.setup(
      ref.read(appDirectoriesProvider).requireValue,
      ref.read(debugModeNotifierProvider),
      3,
    );
    if (response.isNotEmpty) throw StateError('setup');
    _frontClosed = false;
    await startListeningLogs('fg', core.fgClient);
  }

  Future<void> _listenBackground({bool starting = false}) async {
    await startListeningLogs('bg', core.bgClient);
    await startListeningStatus('bg', core.bgClient, starting: starting);
  }

  // Native recovery can replace the server while the activity remains visible.
  // Subscribe to its initial CoreInfo instead of inferring STARTED from a probe.
  Future<void> syncAndroidStatus({int? session, int? reconnects}) async {
    if (!core.android || !core.isInitialized() || _stopping) return;
    final verified = session == null || reconnects == null ? null : (session, reconnects);
    await _backQueue.run(() async {
      if (_stopping) return;
      final replaced = verified != null && verified.$2 > 0 && verified != _verifiedSession;
      if (!replaced && !recoveringStart && subscriptions.containsKey('bgStatusListener')) return;
      if (!await core.isActiveBg() || _stopping) return;
      await stopListenSingle('bg');
      await core.renewBackground();
      await _listenBackground();
      _verifiedSession = verified;
      recoveringStart = false;
      ref.read(coreRestartSignalProvider.notifier).restart();
    });
  }

  CoreStatus currentState = const CoreStatus.stopped();
  final statusController = BehaviorSubject<CoreStatus>();
  final logController = BehaviorSubject<List<LogMessage>>();
  final CallOptions? grpcOptions = null; //CallOptions(timeout: const Duration(milliseconds: 10000));
  final Map<String, StreamSubscription?> subscriptions = {};
  List<OutboundGroup> latest = [];

  Future<void> init() async {
    await setup()
        .mapLeft((e) {
          loggy.error(e);
          if (PlatformUtils.isIOS) return;
          statusController.add(const CoreStatus.stopped());
          ref.read(inAppNotificationControllerProvider).showErrorToast(e);
        })
        .map((_) {
          loggy.info("Hiddify-core setup done");
          ref.read(coreRestartSignalProvider.notifier).restart();
        })
        .run();
  }

  /// validates config by path and save it
  ///
  /// [path] is used to save validated config
  /// [tempPath] includes base config, possibly invalid
  /// [debug] indicates if debug mode (avoid in prod)

  TaskEither<String, Unit> validateConfigByPath(String path, String tempPath, bool debug) {
    return TaskEither(() async {
      try {
        final response = await core.fgClient.parse(ParseRequest(tempPath: tempPath, configPath: path, debug: false));
        if (response.responseCode != ResponseCode.OK) return left("${response.responseCode} ${response.message}");
      } catch (e) {
        await setup().run();
        final response = await core.fgClient.parse(ParseRequest(tempPath: tempPath, configPath: path, debug: false));
        if (response.responseCode != ResponseCode.OK) return left("${response.responseCode} ${response.message}");
      }
      return right(unit);
    });
  }

  TaskEither<String, String> generateFullConfigByPath(String path) {
    return TaskEither(() async {
      final response = await core.fgClient.parse(ParseRequest(configPath: path, debug: false));
      if (response.responseCode != ResponseCode.OK) return left("${response.responseCode} ${response.message}");
      return right(response.content);
    });
  }

  TaskEither<String, Unit> setup() {
    return TaskEither(() async {
      try {
        if (core.android) {
          await _frontQueue.run(_openFront);
          if (!statusController.hasValue) statusController.add(currentState);
          if (currentState is! CoreStarting) await syncAndroidStatus();
          return right(unit);
        }
        final directories = ref.read(appDirectoriesProvider).requireValue;
        final debug = ref.read(debugModeNotifierProvider);
        final setupResponse = await core.setup(directories, debug, 3);

        if (setupResponse.isNotEmpty) {
          return left(setupResponse);
        }

        await startListeningLogs("fg", core.fgClient);
        // await startListeningStatus("fg", core.fgClient);
        if (!core.isSingleChannel()) {
          await startListeningLogs("bg", core.bgClient);
        }
        statusController.add(currentState);
        await startListeningStatus("bg", core.bgClient);
        // ref.read(coreRestartSignalProvider.notifier).restart();
        return right(unit);
      } catch (e) {
        return left(core.android ? 'Не удалось открыть локальную службу Most' : e.toString());
      }
    });
  }

  TaskEither<String, Unit> changeOptions(SingboxConfigOption options) {
    return TaskEither(() async {
      loggy.debug("changing options");
      if (core.android) {
        // Profile validation and preflight must also work when the VPN is off.
        try {
          final ok = await _frontQueue.run(() async {
            if (_frontClosed || !core.isInitialized()) await _openFront();
            return AndroidRpc.configure(core.fgClient, jsonEncode(options.toJson()), () async {
              await core.closeForeground();
              await _openFront();
              return core.fgClient;
            });
          });
          return ok ? right(unit) : left('Ядро отклонило настройки профиля');
        } on Exception {
          return left('Не удалось передать настройки локальной службе Most');
        }
      }
      try {
        final res = await core.fgClient.changeHiddifySettings(
          ChangeHiddifySettingsRequest(hiddifySettingsJson: jsonEncode(options.toJson())),
        );
        if (res.messageType != MessageType.EMPTY) return left("${res.messageType} ${res.message}");
        await core.bgClient.changeHiddifySettings(
          ChangeHiddifySettingsRequest(hiddifySettingsJson: jsonEncode(options.toJson())),
        );
      } on GrpcError catch (e) {
        if (e.code == StatusCode.unavailable) {
          loggy.debug("background core is not started yet! $e");
        } else {
          rethrow;
        }
      }

      return right(unit);
    });
  }

  bool recoveringStart = false;

  // Status is sent before the RPC finishes. A long panic can lose its
  // gRPC trailers, so keep only the classification for this start.
  bool _cachePanicSeen = false;
  static bool cachePanic(String? message) {
    final text = (message ?? '').toLowerCase().replaceAll('%20', ' ');
    return text.contains('panic: invalid page type:') && text.contains('bbolt') && text.contains('cachefile');
  }

  Future<bool> _recoverStartup(String path, int code, String? message) async {
    if (!Platform.isAndroid) return false;
    try {
      final retry = await const MethodChannel('com.hiddify.app/platform').invokeMethod<bool>('most_start_fault', {
        'path': path,
        'code': code,
        'cache': _cachePanicSeen || cachePanic(message),
      });
      if (retry == true) {
        recoveringStart = true;
        statusController.add(currentState = const CoreStatus.starting());
        return true;
      }
    } on Exception {
      loggy.warning('Recovery service unavailable');
    }
    return false;
  }

  Future<bool> _configureBackground(SingboxConfigOption? settings) async {
    if (settings == null) return false;
    try {
      return await AndroidRpc.configure(core.bgClient, jsonEncode(settings.toJson()), () async {
        await stopListenSingle('bg');
        await core.renewBackground();
        return core.bgClient;
      });
    } on Exception {
      return false;
    }
  }

  TaskEither<ConnectionFailure, Unit> start(
    String path,
    String name,
    bool disableMemoryLimit, {
    SingboxConfigOption? settings,
  }) {
    return TaskEither(() async {
      statusController.add(currentState = const CoreStatus.starting());
      recoveringStart = false;
      loggy.debug("starting");
      if (core.android) {
        _stopping = false;
        await _backQueue.run(() => stopListenSingle('bg'));
      }
      final CoreStatus background;
      try {
        background = await core.setupBackground(path, name);
      } on Exception {
        if (!core.android) rethrow;
        await stop().run();
        return left(const ConnectionFailure.backgroundCoreNotAvailable('Не удалось запустить службу VPN'));
      }
      if (background != const CoreStatus.started()) {
        statusController.add(currentState = const CoreStatus.stopped());
        return left(background.getCoreAlert() ?? const ConnectionFailure.unexpected("failed to start core"));
      }
      if (core.android && !await _configureBackground(settings)) {
        await stop().run();
        return left(const ConnectionFailure.backgroundCoreNotAvailable('Не удалось передать настройки службе VPN'));
      }
      if (!core.isSingleChannel()) await _listenBackground(starting: core.android);
      try {
        _cachePanicSeen = false;
        final res = await core.bgClient.start(
          StartRequest(
            configPath: path,
            enableRawConfig: Platform.isAndroid && path.endsWith('.most-routes.json'),
            configName: name,
            // configContent: content,
            disableMemoryLimit: disableMemoryLimit,
          ),
          options: Platform.isAndroid ? CallOptions(timeout: const Duration(seconds: 20)) : null,
        );
        ref.read(coreRestartSignalProvider.notifier).restart();
        if (res.messageType != MessageType.ALREADY_STARTED && res.messageType != MessageType.EMPTY) {
          if (const {2, 3, 4, 5, 8, 9, 10}.contains(res.messageType.value) &&
              !res.message.toLowerCase().contains('denied') &&
              await _recoverStartup(path, 2, res.message)) {
            return right(unit);
          }
          final alert = res.message.contains("denied") ? CoreAlert.requestVPNPermission : CoreAlert.startFailed;
          currentState = CoreStatus.stopped(
            alert: alert,
            message: "failed to start core ${res.messageType} ${res.message}",
          );

          statusController.add(currentState);

          return left(
            currentState.getCoreAlert() ??
                ConnectionFailure.unexpected("failed to start core ${res.messageType} ${res.message}"),
          );
        }
      } on GrpcError catch (e) {
        if (!(e.message ?? '').toLowerCase().contains('denied') && await _recoverStartup(path, e.code, e.message)) {
          return right(unit);
        }
        if (core.android) {
          if (currentState is CoreStarting) statusController.add(currentState = const CoreStatus.stopped());
          return left(const ConnectionFailure.backgroundCoreNotAvailable('Служба VPN не подтвердила запуск'));
        }
        loggy.error("failed to start bg core: ${e.code}");
        ref.read(coreRestartSignalProvider.notifier).restart();
        if (e.code == StatusCode.unavailable) {
          return left(const ConnectionFailure.unexpected("background core is not started yet!"));
        }
        // throw InvalidConfig(e.message);
        // throw DioException.connectionError(requestOptions: RequestOptions(), reason: e.codeName, error: e);

        // throw DioException(requestOptions: RequestOptions(), error: e);
        return left(const ConnectionFailure.unexpected("failed to start background core"));
      }

      // if (res.messageType != MessageType.EMPTY) return left(res);

      return right(unit);
    });
  }

  TaskEither<String, Unit> stop() {
    return TaskEither(() async {
      loggy.debug("stopping");
      if (core.android) {
        _stopping = true;
        _verifiedSession = null;
        recoveringStart = false;
        statusController.add(currentState = const CoreStatus.stopping());
        // BoxService owns Mobile.close(4), which already calls Stop.
        try {
          await _backQueue.run(() => stopListenSingle('bg'));
          if (!await core.stop()) return left('Служба VPN ещё завершает работу');
          latest = [];
          statusController.add(currentState = const CoreStatus.stopped());
          return right(unit);
        } on Exception {
          return left('Не удалось остановить службу VPN');
        } finally {
          _stopping = false;
        }
      }
      var errMsg = "";
      try {
        final stopping = core.bgClient.stop(Empty());
        if (Platform.isAndroid) {
          await stopping.timeout(const Duration(seconds: 3));
        } else {
          await stopping;
        }
      } on GrpcError catch (e) {
        if (e.code == StatusCode.unknown && !(e.message?.contains("HTTP/2") ?? false)) {
          errMsg = e.message ?? "failed to stop core: $e";

          loggy.error("failed to stop bg core: $e");
        }
      } catch (e) {
        loggy.error("failed to stop bg core: $e");
        // left("failed to stop core: $e");
      }
      if (!await core.stop()) {}
      statusController.add(currentState = const CoreStatus.stopped());
      if (errMsg.isNotEmpty) return left(errMsg);
      return right(unit);
    });
  }

  TaskEither<String, Unit> restart(String path, String name, bool disableMemoryLimit, {SingboxConfigOption? settings}) {
    return TaskEither(() async {
      loggy.debug("restarting");
      if (core.android) {
        if (!await _configureBackground(settings)) return left('Не удалось передать настройки службе VPN');
        if (!subscriptions.containsKey('bgStatusListener')) await _listenBackground();
      }
      try {
        _cachePanicSeen = false;
        final res = await core.bgClient.restart(
          StartRequest(
            configPath: path,
            configName: name,
            enableRawConfig: Platform.isAndroid && path.endsWith('.most-routes.json'),
            disableMemoryLimit: disableMemoryLimit,
            delayStart: true,
          ),
          options: core.android ? CallOptions(timeout: const Duration(seconds: 20)) : null,
        );
        if (res.messageType != MessageType.EMPTY) {
          if (Platform.isAndroid && (_cachePanicSeen || cachePanic(res.message))) {
            if (await _recoverStartup(path, 2, res.message)) return right(unit);
            return left("Ошибка кэша VPN");
          }
          return left("${res.messageType} ${res.message}");
        }
      } on GrpcError catch (e) {
        if (Platform.isAndroid && (_cachePanicSeen || cachePanic(e.message))) {
          if (await _recoverStartup(path, e.code, e.message)) return right(unit);
          return left("Ошибка кэша VPN");
        }
        if (core.android) return left('Служба VPN не подтвердила перезапуск');
        loggy.error("failed to restart bg core: ${e.code}");
        if (e.code == StatusCode.unknown && !(e.message?.contains("HTTP/2 error") ?? false)) {
          return left("${e.message}");
        }
      }

      return right(unit);
      // await stop().run();
      // return await start(path, name, disableMemoryLimit).run();
      // }
      // if (!core.isSingleChannel()) {
      //   await startListeningStatus("bg", core.bgClient);
      //   await startListeningLogs("bg", core.bgClient);
      // }
      // return right(unit);
    });
  }

  TaskEither<String, Unit> resetTunnel() {
    return TaskEither(() async {
      // only available on iOS (and macOS later)
      if (!PlatformUtils.isIOS) {
        throw UnimplementedError("reset tunnel function unavailable on platform");
      }

      // loggy.debug("resetting tunnel");
      final res = await core.resetTunnel();
      if (res) {
        return right(unit);
      }
      return left("failed to reset tunnel");
    });
  }

  // Stream<List<OutboundGroup>> watchGroups() async* {
  //   loggy.debug("watching groups");
  //   yield* core.bgClient.outboundsInfo(Empty()).map((event) => event.items);
  //   // res?.cancel();
  // }

  Stream<OutboundGroup?> watchGroup() async* {
    loggy.debug("watching group");
    // interrupt managed by core

    if (!core.isInitialized()) {
      loggy.debug("core is not initialized, returning empty group stream");
      return;
    }
    try {
      yield* core.bgClient.outboundsInfo(Empty()).map((event) => event.items.isEmpty ? null : event.items.first);
    } catch (e) {
      loggy.error("error watching group: $e");
      rethrow;
    }
    // //emitting first event immediately
    // yield* core.bgClient.outboundsInfo(Empty()).take(1).map((event) => event.items.isEmpty ? null : event.items.first);
    // //emitting other event after every 4 seconds(latest event)
    // yield* core.bgClient.outboundsInfo(Empty()).throttleTime(const Duration(seconds: 4), leading: false, trailing: true).map((event) => event.items.isEmpty ? null : event.items.first);
  }

  Stream<List<OutboundGroup>> watchActiveGroups() async* {
    loggy.info("watching active groups");

    if (!core.isInitialized()) {
      loggy.debug("core is not initialized, returning empty group stream");
      return;
    }

    try {
      yield* core.bgClient
          .mainOutboundsInfo(Empty())
          .map((event) {
            return latest = event.items;
          })
          .startWith(latest);
    } catch (e) {
      loggy.error("error watching active groups: $e");
      rethrow;
    }
  }

  //
  // Stream<SingboxStatus> watchStatus() => _status;

  ResponseStream<SystemInfo> watchStats() {
    loggy.debug("watching stats");
    try {
      return core.bgClient.getSystemInfoStream(Empty());
    } catch (e) {
      loggy.error("error watching stats: $e");
      rethrow;
    }
  }

  TaskEither<String, Unit> selectOutbound(String groupTag, String outboundTag) {
    return TaskEither(() async {
      loggy.debug("selecting outbound");
      try {
        final res = await core.bgClient.selectOutbound(
          SelectOutboundRequest(groupTag: groupTag, outboundTag: outboundTag),
          options: CallOptions(timeout: const Duration(seconds: 1)),
        );
        if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");

        return right(unit);
      } catch (e) {
        loggy.error("error selecting outbound: $e");
        rethrow;
      }
    });
  }

  TaskEither<String, Unit> urlTest(String tag) {
    return TaskEither(() async {
      loggy.debug("url test");
      try {
        final res = await core.bgClient.urlTest(UrlTestRequest(tag: tag));
        if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");

        return right(unit);
      } catch (e) {
        loggy.error("error in url test: $e");
        rethrow;
      }
    });
  }

  List<LogMessage> logBuffer = [];

  // SingboxConfigOption? latestOptions;

  Stream<List<LogMessage>> watchLogs(String path) async* {
    if (!core.isInitialized()) {
      loggy.debug("core is not initialized, returning empty log stream");
      return;
    }
    if (!core.android) {
      await startListeningLogs("bg", core.bgClient);
      await startListeningLogs("fg", core.fgClient);
    }
    try {
      yield* logController.stream;
    } catch (e) {
      loggy.error("error watching logs: $e");
      rethrow;
    }
    // Stream<List<String>> logStream(CoreClient coreClient) {
    //   return coreClient.logListener(Empty()).asBroadcastStream().map((event) => [event.message]).onErrorResume((error, stackTrace) {
    //     loggy.debug('Error in $coreClient: $error, retrying...');
    //     final delay = (currentState == const SingboxStatus.stopped()) ? 5 : 1;
    //     return const Stream<List<String>>.empty().delay(Duration(seconds: delay)).concatWith([logStream(coreClient)]);
    //   });
    // }

    // // Create streams for both fg and bg clients with retry logic
    // final fgLogStream = logStream(core.fgClient);

    // if (core.bgClient == core.fgClient) {
    //   yield* fgLogStream;
    //   return;
    // }
    // final bgLogStream = logStream(core.bgClient);
    // yield* MergeStream([bgLogStream, fgLogStream]);
  }

  TaskEither<String, Unit> clearLogs() {
    return TaskEither(() async {
      loggy.debug("clearing logs");
      logBuffer.clear();
      // final res = await core.bgClient(Empty());
      // if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");
      return right(unit);
    });
  }

  TaskEither<String, WarpResponse> generateWarpConfig({
    required String licenseKey,
    required String previousAccountId,
    required String previousAccessToken,
  }) {
    return TaskEither(() async {
      loggy.debug("generating warp config");
      final warpConfig = await core.fgClient.generateWarpConfig(
        GenerateWarpConfigRequest(
          licenseKey: licenseKey,
          accountId: previousAccountId,
          accessToken: previousAccessToken,
        ),
      );
      // if (warpConfig.code != ResponseCode.OK) return left("${warpConfig.code} ${warpConfig.message}");
      final WarpResponse warp = (
        log: warpConfig.log,
        accountId: warpConfig.account.accountId,
        accessToken: warpConfig.account.accessToken,
        wireguardConfig: jsonEncode(warpConfig.config.toProto3Json()),
      );
      return right(warp);
    });
  }

  Stream<CoreStatus> watchStatus() async* {
    if (!core.android) await startListeningStatus("bg", core.bgClient);
    yield* statusController.stream;
    // .endWith(const CoreStatus.stopped());
  }

  Future<void> startListeningStatus(String key, CoreClient cc, {bool starting = false}) async {
    await listenSingle<CoreStatus>(
      "${key}StatusListener",
      () => cc
          .coreInfoListener(Empty(), options: grpcOptions)
          // The subscription echoes the previous STOPPED before Start runs.
          .skipWhile(
            (event) => starting && event.coreState == CoreStates.STOPPED && event.messageType == MessageType.EMPTY,
          )
          .doOnCancel(() {
            loggy.error("status", "Canceld");
            if (!core.android && currentState == const CoreStatus.started()) currentState = const CoreStatus.stopped();
          })
          .doOnData((event) {
            loggy.debug("status", event);
            if (!core.android && currentState == const CoreStatus.started()) currentState = const CoreStatus.stopped();
          })
          .doOnDone(() {
            loggy.error("status", "done");
            if (!core.android && currentState == const CoreStatus.started()) currentState = const CoreStatus.stopped();
          })
          .transform(
            StreamTransformer<CoreInfoResponse, CoreInfoResponse>.fromHandlers(
              handleDone: (sink) {
                if (!Platform.isAndroid) sink.add(CoreInfoResponse(coreState: CoreStates.STOPPED));
                sink.close();
              },
            ),
          )
          .map((event) {
            if (Platform.isAndroid &&
                key == "bg" &&
                event.coreState == CoreStates.STOPPED &&
                cachePanic(event.message)) {
              _cachePanicSeen = true;
            }
            currentState = CoreStatus.fromCoreInfo(event);
            statusController.add(currentState);
            return currentState;
          }),
      // .endWith(const CoreStatus.stopped())
      onError: (error) {
        loggy.error("Stream error in ${key}StatusListener: $error");

        // currentState = const CoreStatus.stopped();
        // statusController.add(currentState);

        // startListeningStatus(key, cc);
      },
    );
  }

  Future<void> startListeningLogs(String key, CoreClient cc) async {
    final logLevel = ref.read(ConfigOptions.logLevel);
    final coreLogLevel = getCoreLogLevel(logLevel);
    final listenKey = "${key}LogListener";
    // await stopListenSingle(listenKey);
    await listenSingle<LogMessage>(listenKey, () {
      return cc.logListener(LogRequest(level: coreLogLevel), options: grpcOptions).map((event) {
        // Handle incoming event
        logBuffer.add(event);
        if (logBuffer.length > 300) {
          logBuffer.removeAt(0);
        }
        logController.add(logBuffer);
        // loggy.log(getLogLevel(event.level), event.message);
        event.message.split('\n').forEach((line) {
          loggy.log(getLogLevel(event.level), line);
        });
        return event;
      });
    });
  }

  Future<void> stopListenSingle(String key) async {
    // Collect keys to remove first
    final keysToRemove = subscriptions.entries
        .where((entry) => entry.key.startsWith(key))
        .map((entry) => entry.key)
        .toList();

    // Cancel and remove
    for (final k in keysToRemove) {
      final sub = subscriptions.remove(k);
      if (sub == null) continue;
      if (!core.android) {
        await sub.cancel();
        continue;
      }
      try {
        await sub.cancel().timeout(const Duration(seconds: 1));
      } on Exception {
        // A terminated server must never prevent a native stop.
      }
    }
  }

  Future<StreamSubscription<T>?> listenSingle<T>(
    String key,
    Stream<T> Function() stream, {
    Function(dynamic error)? onError,
  }) async {
    if (subscriptions.containsKey(key)) {
      // return subscriptions[key] as StreamSubscription<T>?;
      await stopListenSingle(key);
    }
    late final StreamSubscription<T> subscription;
    void remove() {
      if (identical(subscriptions[key], subscription)) subscriptions.remove(key);
    }

    subscription = stream().listen(
      (_) {},
      cancelOnError: true,
      onDone: remove,
      onError: (Object error) {
        remove();
        onError?.call(error);
      },
    );
    subscriptions[key] = subscription;
    return subscription;
  }

  loggyl.LogLevel getLogLevel(LogLevel level) {
    return switch (level) {
      LogLevel.DEBUG => loggyl.LogLevel.debug,
      LogLevel.INFO => loggyl.LogLevel.info,
      LogLevel.WARNING => loggyl.LogLevel.warning,
      LogLevel.ERROR => loggyl.LogLevel.error,
      LogLevel.FATAL => loggyl.LogLevel.error,
      _ => loggyl.LogLevel.info, // Default case
    };
  }

  LogLevel getCoreLogLevel(config_log_level.LogLevel level) {
    return switch (level) {
      config_log_level.LogLevel.trace => LogLevel.TRACE,
      config_log_level.LogLevel.debug => LogLevel.DEBUG,
      config_log_level.LogLevel.info => LogLevel.INFO,
      config_log_level.LogLevel.warn => LogLevel.WARNING,
      config_log_level.LogLevel.error => LogLevel.ERROR,
      config_log_level.LogLevel.fatal => LogLevel.FATAL,
      config_log_level.LogLevel.panic => LogLevel.FATAL,
    };
  }

  Future<void> closeFront() async {
    if (core.android) {
      await _frontQueue.run(() async {
        if (!core.isInitialized()) return;
        await stopListenSingle('fg');
        try {
          await core.fgClient.close(
            CloseRequest(mode: SetupMode.GRPC_NORMAL_INSECURE),
            options: CallOptions(timeout: const Duration(seconds: 2)),
          );
        } on GrpcError {
          // The foreground server may close its own transport before replying.
        } finally {
          _frontClosed = true;
          await core.closeForeground();
        }
      });
      return;
    }
    if (!core.isInitialized()) {
      return;
    }
    if (!core.isSingleChannel()) {
      await stopListenSingle("fg");
      await stopListenSingle("bg");
      try {
        await core.fgClient.close(CloseRequest(mode: SetupMode.GRPC_NORMAL_INSECURE));
      } catch (e) {}
      try {
        await core.fgClient.close(CloseRequest(mode: SetupMode.GRPC_NORMAL));
      } catch (e) {}
    }
  }
}
