// Codex (OpenAI) — 12.11.2026
// Pure Dart regression checks; never loads a native core or starts a VPN.
import 'dart:convert';
import '../lib/features/strict_mode/strict_server_policy.dart';

void check(bool condition, String name) {
  if (!condition) throw StateError('FAIL: $name');
}

void refused(void Function() operation, String name) {
  try {
    operation();
  } on StateError {
    return;
  }
  throw StateError('FAIL: $name was not refused');
}

Map<String, dynamic> node(String host, String name, {String uuid = 'test-uuid', bool grpc = false}) => {
  'type': 'vless',
  'tag': name,
  'server': host,
  'server_port': 443,
  'uuid': uuid,
  if (grpc) 'transport': {'type': 'grpc', 'service_name': 'test-service'},
};

void main() {
  final first = node('192.0.2.1', 'First');
  final second = node('192.0.2.2', 'Second');
  final content = jsonEncode({
    'outbounds': [
      {
        'type': 'selector',
        'tag': 'select',
        'outbounds': ['First', 'Second', 'direct'],
      },
      first,
      second,
      {'type': 'direct', 'tag': 'direct'},
    ],
    'endpoints': [
      {'type': 'wireguard', 'tag': 'another-vpn'},
    ],
  });
  final catalog = StrictServerPolicy.catalog(content);
  check(catalog.length == 2, 'only supported real servers in catalog');
  final pin = StrictModeState(enabled: true, profileId: 'profile', identity: catalog[1].identity, label: 'Second');
  final restricted = jsonDecode(StrictServerPolicy.restrict(content, pin, 'profile')) as Map;
  check((restricted['outbounds'] as List).length == 1, 'no alternative outbound');
  check(restricted['outbounds'][0]['server'] == '192.0.2.2', 'chosen server retained');
  check(!restricted.containsKey('endpoints'), 'no endpoint/second tunnel');
  final renamed = jsonEncode({
    'outbounds': [node('192.0.2.2', 'New name', uuid: 'rotated-uuid')],
  });
  final next = jsonDecode(StrictServerPolicy.restrict(renamed, pin, 'profile'));
  check(next['outbounds'][0]['uuid'] == 'rotated-uuid', 'rename and credential rotation keep pin');
  check(!pin.encode().contains('test-uuid') && !pin.encode().contains('rotated-uuid'), 'no credentials in preference');
  refused(
    () => StrictServerPolicy.restrict(
      jsonEncode({
        'outbounds': [first],
      }),
      pin,
      'profile',
    ),
    'missing server',
  );
  refused(() => StrictServerPolicy.restrict(content, pin, 'another-profile'), 'different profile');
  refused(
    () => StrictServerPolicy.restrict(
      jsonEncode({
        'outbounds': [second, second],
      }),
      pin,
      'profile',
    ),
    'ambiguous identity',
  );
  final grpc = StrictServerPolicy.catalog(
    jsonEncode({
      'outbounds': [node('192.0.2.2', 'gRPC', grpc: true)],
    }),
  );
  check(grpc.single.identity != pin.identity, 'transport pinned independently');
  final chained = {...second, 'detour': 'another-vpn'};
  check(
    StrictServerPolicy.catalog(
      jsonEncode({
        'outbounds': [chained],
      }),
    ).isEmpty,
    'nested explicit tunnel refused',
  );
  check(StrictModeState.decode(pin.encode()).identity == pin.identity, 'persistence roundtrip');
  check(StrictModeState.decode('invalid').enabled, 'corrupt preference fails closed');
  check(!StrictModeState.decode(null).enabled, 'new user unchanged auto');
  check(
    StrictServerPolicy.restrict(content, const StrictModeState(), 'profile') == content,
    'non-strict unchanged bytes',
  );
  print('PASS: 15 strict-policy checks; no native core, no VPN');
}
