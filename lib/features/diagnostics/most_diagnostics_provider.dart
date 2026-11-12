// Codex (OpenAI) — 12.11.2026
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/features/diagnostics/diagnostic_journal.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

final mostDiagnosticsProvider = Provider<MostDiagnostics>((ref) {
  final directories = ref.watch(appDirectoriesProvider).requireValue;
  final info = ref.read(appInfoProvider).valueOrNull;
  final journal = DiagnosticJournal(directories.workingDir);
  final monitor = MostDiagnostics(journal);
  if (Platform.isAndroid) {
    unawaited(
      journal.record(DiagnosticEvent.app, {
        'app_version': '${info?.version ?? 'unknown'}+${info?.buildNumber ?? 'unknown'}',
        'core_version': const String.fromEnvironment('MOST_CORE_VERSION', defaultValue: 'unknown'),
      }),
    );
  }
  ref.onDispose(monitor.stop);
  return monitor;
});

class MostDiagnostics {
  MostDiagnostics(this.journal);
  final DiagnosticJournal journal;
  static const _channel = MethodChannel('com.hiddify.app/platform');
  Timer? _timer;
  int _session = 0;
  int _port = 0;
  bool _checking = false;
  bool _connected = false;
  String? _lastCoreState;

  void stateChanged(String state, int port) {
    if (_lastCoreState == state && (state != 'started' || port == _port)) return;
    _lastCoreState = state;
    unawaited(journal.record(DiagnosticEvent.coreState, {'state': state}));
    if (state == 'started') {
      started(port);
    } else {
      stop();
    }
  }

  void started(int port) {
    if (!Platform.isAndroid) return;
    if (_connected && _port == port) return;
    stop();
    _port = port;
    _connected = true;
    _timer ??= Timer.periodic(const Duration(seconds: 60), (_) => unawaited(check()));
    unawaited(check());
  }

  void stop() {
    _connected = false;
    _session++;
    _timer?.cancel();
    _timer = null;
  }

  Future<void> check() async {
    if (!Platform.isAndroid || !_connected || _checking) return;
    _checking = true;
    final session = _session;
    try {
      try {
        final state = await _channel.invokeMapMethod<String, Object?>('most_network_state');
        if (session == _session) await journal.record(DiagnosticEvent.network, state ?? {});
      } catch (_) {
        await journal.record(DiagnosticEvent.network, {'outcome': 'unavailable'});
      }
      final watch = Stopwatch()..start();
      try {
        await InternetAddress.lookup('ya.ru').timeout(const Duration(seconds: 6));
        if (session == _session) {
          await journal.record(DiagnosticEvent.probe, {'outcome': 'dns', 'ms': watch.elapsedMilliseconds});
        }
      } catch (error) {
        if (session == _session) {
          await journal.record(DiagnosticEvent.probe, {
            'outcome': 'dns',
            'failure_type': error.runtimeType.toString(),
            'ms': watch.elapsedMilliseconds,
          });
        }
      }
      if (session != _session) return;
      await Future.wait([
        _http('ru_system', Uri.parse('https://ya.ru/'), null, session),
        _http('vpn_https', Uri.parse('https://www.gstatic.com/generate_204'), _port, session),
      ]);
    } finally {
      _checking = false;
    }
  }

  Future<void> _http(String probe, Uri uri, int? proxyPort, int session) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    if (proxyPort != null) {
      if (proxyPort < 1 || proxyPort > 65535) {
        client.close(force: true);
        return;
      }
      // No DIRECT fallback. This probe must actually reach the local VPN proxy.
      client.findProxy = (_) => 'PROXY 127.0.0.1:$proxyPort';
    }
    final watch = Stopwatch()..start();
    try {
      final request = await client.getUrl(uri).timeout(const Duration(seconds: 8));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, 'Most-Diagnostics');
      final response = await request.close().timeout(const Duration(seconds: 8));
      final status = response.statusCode;
      await response.listen((_) {}).cancel();
      if (session == _session) {
        await journal.record(DiagnosticEvent.probe, {
          'outcome': probe,
          'http_status': status,
          'ms': watch.elapsedMilliseconds,
        });
      }
    } catch (error) {
      if (session == _session) {
        await journal.record(DiagnosticEvent.probe, {
          'outcome': probe,
          'failure_type': error.runtimeType.toString(),
          'ms': watch.elapsedMilliseconds,
        });
      }
    } finally {
      client.close(force: true);
    }
  }
}
