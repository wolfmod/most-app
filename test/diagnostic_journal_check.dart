// Codex (OpenAI) — 12.11.2026
// Pure Dart fixture test. No HTTP/native/VPN calls.
import 'dart:io';
import 'dart:convert';
import '../lib/features/diagnostics/diagnostic_report.dart';
import '../lib/features/diagnostics/diagnostic_journal.dart';

Future<void> main() async {
  const secret = 'not-a-real-secret-VLESS-uuid-subscription-token';
  final safe = DiagnosticJournal.sanitize({
    'phase': secret,
    'password': secret,
    'url': secret,
    'uuid': secret,
    'token': secret,
    'outcome': 'timeout',
    'ms': 42,
    'strict': true,
    'failure_type': 'SocketException: $secret',
  });
  if (safe.length != 3 || safe.toString().contains(secret)) throw StateError('Sanitization failed');
  if (DiagnosticJournal.sanitize({'phase': 'settings'})['phase'] != 'settings') throw StateError('Phase missing');
  final temporary = await Directory.systemTemp.createTemp('most-journal-check-');
  final journal = DiagnosticJournal(temporary, maxBytes: 512);
  for (var i = 0; i < 50; i++) {
    await journal.record(DiagnosticEvent.probe, {'outcome': 'vpn_https', 'ms': i, 'password': secret, 'session': i});
  }
  if (await journal.current.length() > 512 || await journal.previous.length() > 512) {
    throw StateError('Rotation bounds exceeded');
  }
  final exported = await journal.export(Directory('${temporary.path}/export'));
  final text = await exported.readAsString();
  if (text.contains(secret) || !text.contains('"session":49')) throw StateError('Export/ordering failed');
  final now = DateTime.utc(2026, 1, 1, 12);
  int ago(int n) => now.subtract(Duration(minutes: n)).millisecondsSinceEpoch;
  final report = DiagnosticReport(
    [
      jsonEncode({
        'event': 'connectRequested',
        'time': now.subtract(const Duration(minutes: 5)).toIso8601String(),
        'model': 'Private',
        'failure_type': 'Private',
        'app_version': 'Private',
      }),
      'broken',
    ],
    {
      'ssid': secret,
      'bssid': secret,
      'history': [
        '${ago(80)} network wifi',
        '${ago(18)} #1 restart core-4',
        '${ago(10)} #2 rebuild',
        '${ago(2)} #3 start HEALTHY 300ms',
        '${ago(1)} #3 $secret',
        '${ago(0)} #9 Private HEALTHY 100ms',
      ],
    },
    now,
    version: '1.4.1+13',
  );
  final expected = [4, 5, 6, 7];
  for (final period in ReportPeriod.values) {
    final lines = report.lines(period);
    final content = lines.join();
    if (lines.length != expected[period.index] ||
        content.contains(secret) ||
        content.contains('Private') ||
        !content.contains('1.4.1+13') ||
        !content.contains('HEALTHY'))
      throw StateError('Report filtering failed $period');
    final dates = lines.skip(1).map((line) => DateTime.parse(jsonDecode(line)['time'] as String)).toList();
    for (var i = 1; i < dates.length; i++) {
      if (dates[i].isBefore(dates[i - 1])) throw StateError('Time order');
    }
  }
  print('PASS: periods, ordered recovery, sanitized report');
  print('PASS: allow-list, secret stripping, bounded rotation, export ordering; no network');
}
