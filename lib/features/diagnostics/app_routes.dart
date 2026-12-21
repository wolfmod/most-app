// Codex (OpenAI) — 21.12.2026
import 'dart:convert';
import 'dart:io';

import 'package:hiddify/features/strict_mode/strict_server_policy.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';

class AppRoutes {
  static const key = 'most_routes_v1';
  const AppRoutes([this.profile = '', this.pins = const {}]);
  final String profile;
  final Map<String, String> pins;

  factory AppRoutes.read(String? raw) {
    if (raw == null || raw.isEmpty) return const AppRoutes();
    final value = jsonDecode(raw) as Map<String, dynamic>;
    final pins = Map<String, String>.from(value['pins'] as Map);
    if (value['v'] != 1 || pins.keys.any((p) => !RegExp(r'^[\w]+(\.[\w]+)+$').hasMatch(p) || p == 'ru.most.app')) {
      throw const FormatException('Неверные назначения приложений');
    }
    return AppRoutes(value['profile'] as String, pins);
  }
  String encode() => jsonEncode({'v': 1, 'profile': profile, 'pins': pins});

  Map<String, List<String>> groups(List<StrictServerChoice> servers, String id) {
    if (id != profile) throw StateError('Проверьте назначения приложений для нового профиля.');
    final result = <String, List<String>>{};
    for (final entry in pins.entries) {
      final chosen = servers.where((s) => s.identity == entry.value).toList();
      if (chosen.length != 1) throw StateError('Сервер приложения отсутствует или неоднозначен. Измените назначение.');
      final tag = chosen.single.outbound['tag'] as String?;
      if (tag == null || tag.isEmpty) throw StateError('Нет имени сервера');
      (result[tag] ??= []).add(entry.key);
    }
    return result;
  }

  // hcore 4.1.0 replaces input.route. Supply an explicit, locally built sing-box
  // configuration only for the supported Most VLESS profile. Never run arbitrary raw input.
  String build(String original, String id, StrictModeState pin, SingboxConfigOption opt) {
    final servers = StrictServerPolicy.catalog(original);
    final bindings = groups(servers, id);
    if (!opt.enableTun ||
        opt.executeConfigAsIs ||
        opt.enableFakeDns ||
        opt.allowConnectionFromLan ||
        opt.warp.enable ||
        opt.warp2.enable ||
        opt.blockAds ||
        opt.rules.isNotEmpty) {
      throw StateError(
        'Маршруты приложений требуют стандартного VPN без WARP, своих правил, фильтра рекламы, LAN-прокси и Fake DNS.',
      );
    }
    if (pin.enabled) StrictServerPolicy.restrict(original, pin, id);
    final tags = servers.map((s) => s.outbound['tag']).whereType<String>().toList();
    if (tags.toSet().length != servers.length ||
        tags.any((t) => t.isEmpty || t.contains('§') || const {'select', 'balance', 'lowest', 'direct'}.contains(t))) {
      throw StateError('Имена серверов должны быть уникальны.');
    }
    if (pin.enabled &&
        bindings.keys.any((tag) => tag != servers.singleWhere((s) => s.identity == pin.identity).outbound['tag'])) {
      throw StateError('Назначения конфликтуют со строгим режимом. Выберите один сервер.');
    }
    final active = servers.where((s) => !pin.enabled || s.identity == pin.identity).toList();
    final available = active.map((s) => s.outbound['tag'] as String).toList();
    final region = opt.region;
    final geo = RegExp(r'^[a-z]{2}$').hasMatch(region);
    final seconds = opt.urlTestInterval.inSeconds.clamp(60, 86400);
    final dns = <Map<String, dynamic>>[];
    void resolver(String tag, String address, String? via) {
      if (address == 'local' && via == null) {
        dns.add({'type': 'local', 'tag': tag});
        return;
      }
      final uri = Uri.parse(address.contains('://') ? address : 'udp://$address');
      if (!['tcp', 'udp', 'https', 'tls'].contains(uri.scheme) || uri.host.isEmpty)
        throw StateError('Проверьте настройки DNS');
      dns.add({
        'tag': tag,
        'type': uri.scheme,
        'server': uri.host,
        if (uri.hasPort) 'server_port': uri.port,
        if (uri.scheme == 'https' && uri.path.isNotEmpty) 'path': uri.path,
        if (via != null) 'detour': via,
        if (InternetAddress.tryParse(uri.host) == null) 'domain_resolver': 'bootstrap',
      });
    }

    resolver('bootstrap', 'udp://1.1.1.1', null);
    resolver('local-dns', opt.directDnsAddress, null);
    resolver('remote', opt.remoteDnsAddress, 'select');
    final appRules = <Map<String, dynamic>>[];
    final dnsRules = <Map<String, dynamic>>[];
    for (final entry in bindings.entries) {
      final tag = 'app-dns-' + appRules.length.toString();
      resolver(tag, opt.remoteDnsAddress, entry.key);
      appRules.add({'package_name': entry.value, 'outbound': entry.key});
      dnsRules.add({'package_name': entry.value, 'server': tag});
    }
    return jsonEncode({
      'log': {'level': 'warn', 'timestamp': false},
      'inbounds': [
        {
          'type': 'tun',
          'tag': 'tun-in',
          'address': ['172.19.0.1/28', 'fdfe:dcba:9876::1/126'],
          'auto_route': true,
          'strict_route': opt.strictRoute,
          'stack': opt.tunImplementation.name,
          'mtu': opt.mtu,
        },
        {'type': 'mixed', 'tag': 'mixed-in', 'listen': '127.0.0.1', 'listen_port': opt.mixedPort},
      ],
      'outbounds': [
        {
          'type': 'selector',
          'tag': 'select',
          'outbounds': [
            if (available.length > 1) ...['balance', 'lowest'],
            ...available,
          ],
          'default': available.length > 1 ? 'balance' : available.first,
          'interrupt_exist_connections': true,
        },
        if (available.length > 1)
          for (final tag in ['balance', 'lowest'])
            {
              'type': 'balancer',
              'tag': tag,
              'strategy': tag == 'balance' ? opt.balancerStrategy.key : 'lowest-delay',
              'outbounds': available,
              'tolerance': 1,
              'delay_acceptable_ratio': 2,
              'interrupt_exist_connections': true,
            },
        for (final s in active) s.outbound,
        {'type': 'direct', 'tag': 'direct §hide§'},
      ],
      'experimental': {
        'cache_file': {'enabled': true, 'path': 'data/most-apps.db'},
        'monitoring': {
          'urls': [opt.connectionTestUrl, 'https://www.gstatic.com/generate_204'],
          'interval': '${seconds}s',
          'idle_timeout': '${seconds * 3}s',
          'debounce_window': '500ms',
        },
      },
      'dns': {
        'servers': dns,
        'final': 'remote',
        'independent_cache': true,
        'reverse_mapping': true,
        'strategy': opt.ipv6Mode.key,
        'rules': [
          ...dnsRules,
          if (geo) ...[
            {
              'domain_suffix': ['.$region'],
              'server': 'local-dns',
            },
            {
              'rule_set': ['geosite-$region'],
              'server': 'local-dns',
            },
          ],
        ],
      },
      'route': {
        'find_process': true,
        'final': 'select',
        'default_domain_resolver': 'local-dns',
        'rules': [
          {'action': 'sniff'},
          {'protocol': 'dns', 'action': 'hijack-dns'},
          if (opt.bypassLan) {'ip_is_private': true, 'outbound': 'direct §hide§'},
          ...appRules,
          if (geo) ...[
            {
              'domain_suffix': ['.$region'],
              'outbound': 'direct §hide§',
            },
            {
              'rule_set': ['geoip-$region', 'geosite-$region'],
              'outbound': 'direct §hide§',
            },
          ],
        ],
        if (geo)
          'rule_set': [
            for (final tag in ['geoip-$region', 'geosite-$region'])
              {
                'type': 'remote',
                'tag': tag,
                'format': 'binary',
                'download_detour': 'select',
                'update_interval': '120h',
                'url': 'https://raw.githubusercontent.com/hiddify/hiddify-geo/rule-set/country/$tag.srs',
              },
          ],
      },
    });
  }
}
