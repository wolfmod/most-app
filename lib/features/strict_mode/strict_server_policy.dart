// Codex (OpenAI) — 12.11.2026
import 'dart:convert';

/// A pin identifies an endpoint/transport, never a display tag or credential.
class StrictServerChoice {
  const StrictServerChoice({required this.identity, required this.label, required this.outbound});
  final String identity;
  final String label;
  final Map<String, dynamic> outbound;
}

class StrictModeState {
  const StrictModeState({this.enabled = false, this.profileId, this.identity, this.label});
  final bool enabled;
  final String? profileId;
  final String? identity;
  final String? label;

  factory StrictModeState.decode(String? stored) {
    if (stored == null) return const StrictModeState();
    try {
      final data = jsonDecode(stored) as Map<String, dynamic>;
      if (data['version'] != 1 || data['enabled'] is! bool) throw const FormatException();
      return StrictModeState(
        enabled: data['enabled'] as bool,
        profileId: data['profileId'] as String?,
        identity: data['identity'] as String?,
        label: data['label'] as String?,
      );
    } catch (_) {
      // Corrupt storage must not silently change a previously strict user to auto.
      return const StrictModeState(enabled: true);
    }
  }

  String encode() =>
      jsonEncode({'version': 1, 'enabled': enabled, 'profileId': profileId, 'identity': identity, 'label': label});
}

class StrictServerPolicy {
  static List<StrictServerChoice> catalog(String content) {
    final parsed = jsonDecode(content);
    if (parsed is! Map<String, dynamic> || parsed['outbounds'] is! List) {
      throw const FormatException('Не удалось прочитать список серверов. Обновите подписку.');
    }
    final choices = <StrictServerChoice>[];
    for (final item in parsed['outbounds'] as List) {
      if (item is! Map<String, dynamic> || item['type'] != 'vless') continue;
      final server = item['server'];
      final port = item['server_port'];
      final transport = item['transport'];
      final transportType = transport is Map ? transport['type'] : 'tcp';
      if (server is! String || server.isEmpty || port is! int || port < 1 || port > 65535) continue;
      if (transportType != 'tcp' && transportType != 'grpc') continue;
      if (item['detour'] != null && item['detour'] != '' && item['detour'] != 'direct') continue;
      final identity = jsonEncode({
        'type': 'vless',
        'server': server.toLowerCase(),
        'port': port,
        'transport': transportType,
        'service': transport is Map ? transport['service_name'] ?? '' : '',
        'flow': item['flow'] ?? '',
      });
      final tag = item['tag'];
      final label = tag is String && tag.isNotEmpty ? tag : '$server:$port';
      choices.add(StrictServerChoice(identity: identity, label: label, outbound: item));
    }
    return choices;
  }

  static String restrict(String content, StrictModeState pin, String profileId) {
    if (!pin.enabled) return content;
    if (pin.profileId != profileId || pin.identity == null) {
      throw StateError('Для строгого режима выберите сервер этого профиля.');
    }
    final matches = catalog(content).where((choice) => choice.identity == pin.identity).toList();
    if (matches.length != 1) {
      throw StateError(
        'Закреплённый сервер отсутствует или неоднозначен. Выберите сервер заново; автозамена запрещена.',
      );
    }
    // Core 4.1.0 builds its normal direct/DNS/routing policy around this single
    // endpoint. No other tunnel, balancing group or endpoint enters the builder.
    return jsonEncode({
      'outbounds': [matches.single.outbound],
    });
  }
}
