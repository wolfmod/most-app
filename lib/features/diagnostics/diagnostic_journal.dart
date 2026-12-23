// Codex (OpenAI) — 12.11.2026
import 'dart:convert';
import 'dart:io';

enum DiagnosticEvent { app, connectRequested, restartRequested, stopRequested, coreState, result, network, probe }

/// Bounded local allow-list journal. Never accepts URLs, tokens or raw errors.
class DiagnosticJournal {
  DiagnosticJournal(this.directory, {this.maxBytes = 65536});
  final Directory directory;
  final int maxBytes;
  Future<void> _queue = Future.value();
  int _pending = 0;
  File get current => File('${directory.path}/most-diagnostics.jsonl');
  File get previous => File('${directory.path}/most-diagnostics.previous.jsonl');

  static Map<String, Object> sanitize(Map<String, Object?> data) {
    final safe = <String, Object>{};
    for (final entry in data.entries) {
      final key = entry.key;
      final value = entry.value;
      if (const {'strict', 'validated', 'internet', 'battery_exempt', 'system_vpn'}.contains(key) && value is bool) {
        safe[key] = value;
      } else if (const {'ms', 'http_status', 'sdk', 'session'}.contains(key) && value is int && value >= 0) {
        safe[key] = value;
      } else if (key == 'transport' &&
          value is String &&
          const {'wifi', 'cellular', 'ethernet', 'vpn', 'other', 'none'}.contains(value)) {
        safe[key] = value;
      } else if (key == 'state' &&
          value is String &&
          const {'starting', 'started', 'stopping', 'stopped'}.contains(value)) {
        safe[key] = value;
      } else if (key == 'outcome' &&
          value is String &&
          const {
            'ok',
            'recovering',
            'failed',
            'timeout',
            'socket',
            'tls',
            'unavailable',
            'dns',
            'ru_system',
            'vpn_https',
          }.contains(value)) {
        safe[key] = value;
      } else if (const {'app_version', 'core_version'}.contains(key) &&
          value is String &&
          RegExp(r'^\d{1,5}\.\d{1,5}\.\d{1,5}(?:\+\d{1,9})?$').hasMatch(value)) {
        safe[key] = value;
      } else if (key == 'phase' && value is String && const {'setup', 'settings', 'profile', 'service'}.contains(value)) {
        safe[key] = value;
      } else if (key == 'failure_type' &&
          value is String &&
          const {
            'UnexpectedConnectionFailure',
            'MissingVpnPermission',
            'MissingNotificationPermission',
            'MissingPrivilege',
            'InvalidConfigOption',
            'InvalidConfig',
            'BackgroundCoreNotAvailable',
            'MissingWarpLicense',
            'SocketException',
            'TimeoutException',
            'HandshakeException',
            'HttpException',
            'TlsException',
          }.contains(value)) {
        safe[key] = value;
      }
    }
    return safe;
  }

  Future<void> record(DiagnosticEvent event, [Map<String, Object?> data = const {}]) {
    if (_pending >= 64) return Future.value();
    _pending++;
    final line =
        '${jsonEncode({'time': DateTime.now().toUtc().toIso8601String(), 'event': event.name, ...sanitize(data)})}\n';
    return _queue = _queue.then((_) async {
      try {
        await directory.create(recursive: true);
        if (await current.exists() && await current.length() + utf8.encode(line).length > maxBytes) {
          if (await previous.exists()) await previous.delete();
          await current.rename(previous.path);
        }
        await current.writeAsString(line, mode: FileMode.append, flush: true);
      } catch (_) {
        // Diagnostic storage failures must never interrupt connection/stop.
      } finally {
        _pending--;
      }
    });
  }

  Future<List<String>> readLines() async {
    await _queue.timeout(const Duration(seconds: 5));
    final lines = <String>[];
    for (final file in [previous, current]) {
      if (!await file.exists()) continue;
      for (final line in await file.readAsLines()) {
        try {
          final entry = jsonDecode(line) as Map<String, dynamic>;
          final event = DiagnosticEvent.values.byName(entry['event'] as String);
          final when = DateTime.parse(entry['time'] as String).toUtc();
          if (DateTime.now().toUtc().difference(when) > const Duration(days: 2)) continue;
          final time = when.toIso8601String();
          lines.add(jsonEncode({'time': time, 'event': event.name, ...sanitize(entry)}));
        } catch (_) {
          /* Ignore an incomplete last line after process termination. */
        }
      }
    }
    return lines;
  }

  Future<File> export(Directory temporary) async {
    final lines = await readLines();
    await temporary.create(recursive: true);
    final result = File('${temporary.path}/Most-diagnostics.txt');
    await result.writeAsString(lines.join('\n'), flush: true);
    return result;
  }
}
