// Codex (OpenAI) — 22.12.2026
import 'dart:convert';

import 'package:hiddify/features/diagnostics/diagnostic_journal.dart';

enum ReportPeriod {
  session('Последний сеанс'),
  recent('Последние 15 минут'),
  hour('Последний час'),
  all('Вся доступная история');

  const ReportPeriod(this.label);
  final String label;
}

class DiagnosticReport {
  DiagnosticReport(List<String> journal, Map<String, dynamic> status, this.now, {String? version, String? core}) {
    DateTime? request;
    DateTime? app;
    for (final line in journal) {
      try {
        final obj = jsonDecode(line) as Map<String, dynamic>;
        final time = DateTime.parse(obj['time'] as String).toUtc();
        if (!valid(time)) continue;
        final event = DiagnosticEvent.values.byName(obj['event'] as String);
        final fields = DiagnosticJournal.sanitize(obj)..remove('session');
        if (event == DiagnosticEvent.connectRequested) request = time;
        if (event == DiagnosticEvent.app) {
          app = time;
          _versions.addAll({
            for (final k in ['app_version', 'core_version'])
              if (fields[k] != null) k: fields[k]!,
          });
        }
        _events.add((time, {'event': event.name, ...fields}));
      } catch (_) {
        continue;
      }
    }
    _versions.addAll(DiagnosticJournal.sanitize({'app_version': version, 'core_version': core}));
    DateTime? firstNative;
    for (final line in (status['history'] as List? ?? []).whereType<String>()) {
      if (!_native.hasMatch(line)) continue;
      final time = DateTime.fromMillisecondsSinceEpoch(int.parse(line.substring(0, 13)), isUtc: true);
      if (!valid(time)) continue;
      firstNative ??= time;
      _events.add((time, {'event': 'recovery', 'step': line.substring(14)}));
    }
    final start = status['sessionStart'];
    final attached = start is int && start > 0 && start <= now.millisecondsSinceEpoch
        ? DateTime.fromMillisecondsSinceEpoch(start, isUtc: true)
        : null;
    _session = request ?? attached ?? firstNative ?? app ?? now;
    if (attached != null && attached.difference(_session) > const Duration(seconds: 30)) _session = attached;
    _events.sort((a, b) => a.$1.compareTo(b.$1));
    _snapshot = {
      'event': 'snapshot',
      'service_status_available': status.isNotEmpty,
      ...DiagnosticJournal.sanitize({
        for (final k in ['sdk', 'transport', 'validated', 'battery_exempt']) k: status[k],
      }),
      for (final k in ['active', 'ready', 'guard', 'always', 'lockdown'])
        if (status[k] is bool) k: status[k] as bool,
      if (const {
        'off',
        'starting',
        'waiting',
        'checking',
        'recovering',
        'blocked',
        'failed',
        'ok',
        'unknown',
      }.contains(status['stage']))
        'stage': status['stage'] as String,
    };
  }

  final DateTime now;
  final _events = <(DateTime, Map<String, Object>)>[];
  final _versions = <String, Object>{};
  late final Map<String, Object> _snapshot;
  late final DateTime _session;
  bool valid(DateTime time) => !time.isAfter(now) && now.difference(time) <= const Duration(days: 2);

  static final _native = RegExp(
    r'^\d{13} (?:cache (?:detected|isolated|missing|failed|repeated)|preflight [0-8]|network (?:wifi|cellular|ethernet|none|other)|service stopped|#\d{1,9} '
    r'(?:service reset|route (?:switch|confirmed|exhausted)|verified \d+ms|restart-failed|rebuild|(?:selector|profile|guard|probe|restart|tun|setup|close|start) '
    r'(?:rpc-\d{1,2}|port-busy|network|rules|core-\d{1,4}|http-\d{3}|refused|dns|tls|timeout|io|permission|failed)|'
    r'(?:start|timer|check|link|retry|wake|manual) (?:CONFIRM|HEALTHY|REFRESH|HOLD|RESTART|WAIT) -?\d+ms))$',
  );

  List<String> lines(ReportPeriod period) {
    final from = switch (period) {
      ReportPeriod.session => _session,
      ReportPeriod.recent => now.subtract(const Duration(minutes: 15)),
      ReportPeriod.hour => now.subtract(const Duration(hours: 1)),
      ReportPeriod.all => now.subtract(const Duration(days: 2)),
    };
    return [
      jsonEncode({'event': 'report', ..._versions, 'period': period.name, 'created': now.toUtc().toIso8601String()}),
      for (final (time, fields) in _events)
        if (!time.isBefore(from)) jsonEncode({'time': time.toUtc().toIso8601String(), ...fields}),
      jsonEncode({'time': now.toUtc().toIso8601String(), ..._snapshot}),
    ];
  }
}
