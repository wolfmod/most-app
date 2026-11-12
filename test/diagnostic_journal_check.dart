// Codex (OpenAI) — 12.11.2026
// Pure Dart fixture test. No HTTP/native/VPN calls.
import 'dart:io';
import '../lib/features/diagnostics/diagnostic_journal.dart';

Future<void> main() async {
  const secret = 'not-a-real-secret-VLESS-uuid-subscription-token';
  final safe = DiagnosticJournal.sanitize({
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
  print('PASS: allow-list, secret stripping, bounded rotation, export ordering; no network');
}
