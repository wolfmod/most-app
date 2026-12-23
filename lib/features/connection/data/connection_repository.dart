import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/diagnostics/app_routes.dart';

import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/model/directories.dart';
import 'package:hiddify/core/router/dialog/dialog_notifier.dart';
import 'package:hiddify/core/utils/exception_handler.dart';
import 'package:hiddify/features/connection/model/connection_failure.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/diagnostics/diagnostic_journal.dart';
import 'package:hiddify/features/diagnostics/most_diagnostics_provider.dart';
import 'package:hiddify/features/profile/data/profile_path_resolver.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/features/settings/notifier/warp_option/warp_option_notifier.dart';
import 'package:hiddify/features/strict_mode/strict_mode_provider.dart';
import 'package:hiddify/features/strict_mode/strict_server_policy.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hiddify/singbox/model/core_status.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hiddify/utils/utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:meta/meta.dart';

abstract interface class ConnectionRepository {
  SingboxConfigOption? get configOptionsSnapshot;

  TaskEither<ConnectionFailure, Unit> setup();
  Stream<ConnectionStatus> watchConnectionStatus();
  TaskEither<ConnectionFailure, Unit> connect(ProfileEntity activeProfile, bool disableMemoryLimit);
  TaskEither<ConnectionFailure, Unit> disconnect();
  TaskEither<ConnectionFailure, Unit> reconnect(ProfileEntity activeProfile, bool disableMemoryLimit);
}

class ConnectionRepositoryImpl with ExceptionHandler, InfraLogger implements ConnectionRepository {
  ConnectionRepositoryImpl({
    required this.ref,
    required this.directories,
    required this.singbox,
    required this.configOptionRepository,
    required this.profilePathResolver,
  });

  final Ref ref;

  final Directories directories;
  final HiddifyCoreService singbox;

  final ConfigOptionRepository configOptionRepository;
  final ProfilePathResolver profilePathResolver;

  SingboxConfigOption? _configOptionsSnapshot;
  @override
  SingboxConfigOption? get configOptionsSnapshot => _configOptionsSnapshot;

  bool _initialized = false;

  @override
  TaskEither<ConnectionFailure, Unit> setup() {
    if (_initialized) return TaskEither.of(unit);
    return exceptionHandler(() {
      loggy.debug("setting up singbox");

      return singbox
          .setup()
          .map((r) {
            _initialized = true;
            return r;
          })
          .mapLeft(UnexpectedConnectionFailure.new)
          .run();
    }, UnexpectedConnectionFailure.new);
  }

  @override
  Stream<ConnectionStatus> watchConnectionStatus() {
    return singbox.watchStatus().map((event) {
      if (Platform.isAndroid) {
        final diagnostics = ref.read(mostDiagnosticsProvider);
        final state = switch (event) {
          CoreStopped() => 'stopped',
          CoreStarting() => 'starting',
          CoreStarted() => 'started',
          CoreStopping() => 'stopping',
        };
        diagnostics.stateChanged(state, _configOptionsSnapshot?.mixedPort ?? ref.read(ConfigOptions.mixedPort));
      }
      return switch (event) {
        CoreStopped() => Disconnected(event.getCoreAlert()),
        CoreStarting() => const Connecting(),
        CoreStarted() => const Connected(),
        CoreStopping() => const Disconnecting(),
      };
    });
  }

  @override
  TaskEither<ConnectionFailure, Unit> connect(ProfileEntity activeProfile, bool disableMemoryLimit) =>
      Platform.isAndroid
      ? _androidConnection(activeProfile, disableMemoryLimit, restart: false)
      : setup().flatMap(
          (_) => applyConfigOption(activeProfile).flatMap(
            (_) =>
                singbox.start(profilePathResolver.file(activeProfile.id).path, activeProfile.name, disableMemoryLimit),
            // .mapLeft(UnexpectedConnectionFailure.new),
          ),
        );

  @override
  TaskEither<ConnectionFailure, Unit> disconnect() {
    if (Platform.isAndroid) {
      final diagnostics = ref.read(mostDiagnosticsProvider);
      diagnostics.stop();
      unawaited(diagnostics.journal.record(DiagnosticEvent.stopRequested));
    }
    return TaskEither(() async {
      if (Platform.isAndroid) {
        try {
          await const MethodChannel('com.hiddify.app/platform').invokeMethod<void>('most_cancel').timeout(const Duration(seconds:1));
        } catch (_) { /* Explicit stop always proceeds. */ }
      }
      return singbox.stop().mapLeft(UnexpectedConnectionFailure.new).run();
    });
  }

  @override
  TaskEither<ConnectionFailure, Unit> reconnect(ProfileEntity activeProfile, bool disableMemoryLimit) =>
      Platform.isAndroid
      ? _androidConnection(activeProfile, disableMemoryLimit, restart: true)
      : applyConfigOption(activeProfile).flatMap(
          (_) => singbox
              .restart(profilePathResolver.file(activeProfile.id).path, activeProfile.name, disableMemoryLimit)
              .mapLeft(UnexpectedConnectionFailure.new),
        );

  // Codex (OpenAI) — 12.11.2026: pin is enforced BEFORE any Android core start.
  TaskEither<ConnectionFailure, Unit> _androidConnection(
    ProfileEntity profile,
    bool disableMemoryLimit, {
    required bool restart,
  }) => TaskEither(() async {
    if (ref.read(strictModeOperationBusyProvider)) {
      return left(const ConnectionFailure.unexpected('Дождитесь сохранения настроек или завершения подключения.'));
    }
    ref.read(strictModeOperationBusyProvider.notifier).state = true;
    final diagnostics = ref.read(mostDiagnosticsProvider);
    unawaited(
      diagnostics.journal.record(restart ? DiagnosticEvent.restartRequested : DiagnosticEvent.connectRequested, {
        'strict': ref.read(strictModeProvider).enabled,
      }),
    );
    try {
      var phase = 'setup';
      final init = restart ? TaskEither<ConnectionFailure, Unit>.of(unit) : setup();
      final result = await init
          .flatMap((_) {
            phase = 'settings';
            return applyConfigOption(profile);
          })
          .flatMap((_) {
            phase = 'profile';
            return _androidConfigPath(profile);
          })
          .flatMap((path) {
            phase = 'service';
            return restart
                ? singbox.restart(path, profile.name, disableMemoryLimit, settings: _configOptionsSnapshot)
                    .mapLeft(UnexpectedConnectionFailure.new)
                : singbox.start(path, profile.name, disableMemoryLimit, settings: _configOptionsSnapshot);
          })
          .run();
      result.match(
        (error) => unawaited(
          diagnostics.journal.record(DiagnosticEvent.result, {
            'outcome': 'failed',
            'phase': phase,
            'failure_type': switch (error) {
              MissingVpnPermission() => 'MissingVpnPermission',
              MissingNotificationPermission() => 'MissingNotificationPermission',
              MissingPrivilege() => 'MissingPrivilege',
              InvalidConfigOption() => 'InvalidConfigOption',
              InvalidConfig() => 'InvalidConfig',
              BackgroundCoreNotAvailable() => 'BackgroundCoreNotAvailable',
              MissingWarpLicense() => 'MissingWarpLicense',
              _ => 'UnexpectedConnectionFailure',
            },
          }),
        ),
        (_) => unawaited(diagnostics.journal.record(DiagnosticEvent.result, {
          'outcome': !restart && singbox.recoveringStart ? 'recovering' : 'ok',
        })),
      );
      return result;
    } finally {
      ref.read(strictModeOperationBusyProvider.notifier).state = false;
    }
  });

  TaskEither<ConnectionFailure, String> _androidConfigPath(ProfileEntity profile) => TaskEither.tryCatch(() async {
    final original = profilePathResolver.file(profile.id);
    final pin = ref.read(strictModeProvider);
    final routes = AppRoutes.read(ref.read(sharedPreferencesProvider).requireValue.getString(AppRoutes.key));
    final options = _configOptionsSnapshot!;
    final mapped = routes.pins.isNotEmpty;
    final target = profilePathResolver.file(mapped ? '${profile.id}.most-routes' : '${profile.id}.most-strict');
    final path = (!mapped && !pin.enabled) ? original.path : target.path;
    if (mapped || pin.enabled) {
      final text = await original.readAsString();
      final restricted = mapped
          ? routes.build(text, profile.id, pin, options)
          : StrictServerPolicy.restrict(text, pin, profile.id);
      final temp = File('${target.path}.tmp');
      await temp.writeAsString(restricted, flush: true);
      await temp.rename(target.path);
    }
    await const MethodChannel('com.hiddify.app/platform').invokeMethod<void>('most_prepare', {
      'port': options.mixedPort,
      'path': path,
      'mapped': mapped,
      'source': original.path,
    });
    return path;
  }, (error, stack) => ConnectionFailure.unexpected(error, stack));

  @visibleForTesting
  TaskEither<ConnectionFailure, Unit> applyConfigOption(ProfileEntity prof) =>
      TaskEither.fromEither(configOptionRepository.fullOptionsOverrided(prof.profileOverride))
          .mapLeft((l) => ConnectionFailure.invalidConfigOption(null, l))
          .flatMap(
            (overridedOptions) => TaskEither.tryCatch(() async {
              final strict = Platform.isAndroid && ref.read(strictModeProvider).enabled;
              if (strict && overridedOptions.executeConfigAsIs) {
                throw const ConnectionFailure.unexpected(
                  'Строгий режим несовместим с запуском произвольного полного конфига. Отключите этот параметр.',
                );
              }
              final effectiveOptions = strict
                  ? overridedOptions.copyWith(
                      warp: overridedOptions.warp.copyWith(enable: false),
                      warp2: overridedOptions.warp2.copyWith(enable: false),
                      enableClashApi: false,
                    )
                  : overridedOptions;
              final isWarpLicenseAgreed = ref.read(warpLicenseNotifierProvider);
              final isWarpEnabled = effectiveOptions.warp.enable || effectiveOptions.warp2.enable;
              if (!isWarpLicenseAgreed && isWarpEnabled) {
                final isAgreed = await ref.read(dialogNotifierProvider.notifier).showWarpLicense();
                if (isAgreed == true) {
                  await ref.read(warpLicenseNotifierProvider.notifier).agree();
                  // return (await applyConfigOption(prof).run()).match((l) => throw l, (_) => unit);
                } else {
                  throw const MissingWarpLicense();
                }
              }
              _configOptionsSnapshot = effectiveOptions;
              final changed = await singbox.changeOptions(effectiveOptions).run();
              if (strict || Platform.isAndroid)
                changed.match((error) => throw ConnectionFailure.unexpected(error), (_) => unit);
              return unit;
            }, (err, st) => err is ConnectionFailure ? err : ConnectionFailure.unexpected(err, st)),
          );
}
