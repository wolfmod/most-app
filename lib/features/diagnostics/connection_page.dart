// Codex (OpenAI) — 21.12.2026
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/diagnostics/app_routes.dart';
import 'package:hiddify/features/diagnostics/report_page.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/strict_mode/strict_mode_provider.dart';
import 'package:hiddify/features/strict_mode/strict_server_policy.dart';

import 'package:hiddify/hiddifycore/hiddify_core_service_provider.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

const mostChannel = MethodChannel('com.hiddify.app/platform');
const stageNames = {
  'off': 'VPN выключен',
  'starting': 'Подключение…',
  'waiting': 'Ожидание сети',
  'checking': 'Проверка связи…',
  'recovering': 'Восстановление…',
  'blocked': 'Интернет приостановлен',
  'failed': 'Защита не подтверждена',
  'ok': 'VPN включён',
  'unknown': 'Связь не проверена',
};
final healthProvider = StreamProvider.autoDispose<Map<String, dynamic>>((ref) async* {
  var running = true;
  ref.onDispose(() => running = false);
  while (running) {
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed ||
        WidgetsBinding.instance.lifecycleState == null) {
      try {
        final snapshot = await mostChannel.invokeMapMethod<String, dynamic>('most_status') ?? {};
        if (!running) return;
        if (snapshot['active'] == true && snapshot['stage'] == 'ok' && snapshot['guard'] == false) {
          // A failed observer rebind must never hide the native guard or delay the stop control.
          unawaited(ref.read(hiddifyCoreServiceProvider).syncAndroidStatus(
            session: snapshot['sessionStart'] as int?,
            reconnects: snapshot['reconnects'] as int?,
          ).catchError((Object _) {
            // A later verified snapshot retries the subscription.
          }));
        }
        yield snapshot;
      } catch (_) {
        yield {'stage': 'unknown'};
      }
    }
    await Future<void>.delayed(const Duration(seconds: 2));
  }
});

String _time(dynamic ms) {
  if (ms is! int || ms == 0) return '—';
  return DateTime.fromMillisecondsSinceEpoch(ms).toString().substring(11, 19);
}

String _fmt(dynamic n, String unit) => n is num && n > 0 ? '$n $unit' : '—';
String _yes(dynamic v) => v == true
    ? 'Включено'
    : v == false
    ? 'Выключено'
    : 'Нет данных';
String _band(int? f) => f == null || f <= 0
    ? '—'
    : f >= 5925
    ? '6 ГГц'
    : f >= 4900
    ? '5 ГГц'
    : '2,4 ГГц';
int? _ch(int? f) {
  if (f == null) return null;
  if (f == 2484) return 14;
  if (f >= 2412 && f <= 2472) return (f - 2407) ~/ 5;
  if (f >= 5000 && f < 5925) return (f - 5000) ~/ 5;
  if (f >= 5955 && f <= 7115) return (f - 5950) ~/ 5;
  return null;
}

class ConnectionPage extends ConsumerStatefulWidget {
  const ConnectionPage({required this.server, super.key});
  final String server;
  @override
  ConsumerState<ConnectionPage> createState() => _Page();
}

class _Page extends ConsumerState<ConnectionPage> {
  int tab = 0;
  bool busy = false;
  String? speed;
  void note(String msg) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> action(String command) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      if (command == 'export') {
        await openDiagnosticsReport(context, ref);
      } else if (command == 'repair_cache') {
        final ok = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            scrollable: true,
            insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
            title: const Text('Сбросить кэш?'),
            content: const Text(
              'Старый кэш сохраним отдельно. Выбор сервера и история проверок могут сброситься. '
              'Подписки и настройки сохранятся.',
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Отмена')),
              FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Сбросить')),
            ],
          ),
        );
        if (ok != true || !mounted) return;
        final result = await mostChannel.invokeMethod<String>('most_repair_cache');
        note(switch (result) {
          'isolated' => 'Старый кэш сохранён отдельно. Включите VPN на главном экране.',
          'missing' => 'Кэша пока нет. Включите VPN на главном экране.',
          'busy' => 'Дождитесь отключения VPN.',
          _ => 'Не удалось изолировать кэш. Сохраните отчёт о соединении.',
        });
      } else if (command == 'speed') {
        final ok = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('Проверить скорость?'),
            content: const Text(
              'Загрузим 2 МиБ с Cloudflare через локальный прокси Most. Возможен расход мобильного трафика. Это короткая оценка, фактический выходной сервер не подтверждён.',
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Отмена')),
              FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Проверить')),
            ],
          ),
        );
        if (ok != true || !mounted) return;
        speed = null;
        final v = await mostChannel.invokeMethod<double>('most_speed');
        if (v != null) speed = v.toStringAsFixed(1);
      } else {
        await mostChannel.invokeMethod<void>('most_$command');
        if (command != 'vpn_settings') note(command == 'check' ? 'Проверяем соединение' : 'Запрошено переподключение');
      }
    } catch (_) {
      note('Не удалось выполнить действие. Проверьте соединение и повторите.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget box(String title, List<Widget> children) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Material(
        color: theme.colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(18),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(title, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              ...children,
            ],
          ),
        ),
      ),
    );
  }

  Widget line(String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: MediaQuery.textScalerOf(context).scale(14) > 19
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
              Text(value),
            ],
          )
        : Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(label, style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ),
              const SizedBox(width: 8),
              Flexible(child: Text(value, textAlign: TextAlign.right)),
            ],
          ),
  );
  Widget toggle(String key, String title, bool enabled, [String? help]) {
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    return SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(title),
      subtitle: help == null ? null : Text(help),
      value: prefs.getBool(key) ?? enabled,
      onChanged: (v) async {
        if (!await prefs.setBool(key, v)) note('Не удалось сохранить');
        if (mounted) setState(() {});
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final d = ref.watch(healthProvider).valueOrNull ?? {};
    final status = d['stage'] as String? ?? 'unknown';
    final connection = ref.watch(connectionNotifierProvider).valueOrNull;
    final connected = connection is Connected;
    final canRepair = connection is Disconnected && d['active'] == false && status == 'off';
    final freq = d['frequency'] as int?;
    final wifi = d['transport'] == 'wifi';
    final records = (d['history'] as List? ?? const []).whereType<String>().toList().reversed;
    final canCheck = !busy && (d['active'] == true || (d['active'] == null && connected));
    return Scaffold(
      appBar: AppBar(
        title: Text(['Диагностика', 'Маршруты', 'Защита'][tab]),
        actions: [
          IconButton(
            tooltip: 'Отчёт о соединении',
            onPressed: busy ? null : () => action('export'),
            icon: const Icon(Icons.article_outlined),
          ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: tab,
        onDestinationSelected: (i) => setState(() => tab = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.monitor_heart_outlined), label: 'Связь'),
          NavigationDestination(icon: Icon(Icons.apps_rounded), label: 'Приложения'),
          NavigationDestination(icon: Icon(Icons.shield_outlined), label: 'Защита'),
        ],
      ),
      body: SafeArea(
        child: tab == 1
            ? const RoutesPage()
            : ListView(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 18),
                children: [
                  if (tab == 0) ...[
                    if (busy) const LinearProgressIndicator(),
                    box(stageNames[status] ?? 'Проверка', [
                      if (d['guard'] == true) const Text('Трафик приостановлен до восстановления VPN.'),
                      if (d['error'] is String && (d['error'] as String).isNotEmpty)
                        line('Последняя ошибка', _describe(d['error'] as String)),
                      line('Сервер', widget.server),
                      line('HTTPS через Most', _fmt(d['ms'], 'мс')),
                      line('Время работы', Duration(seconds: (d['uptime'] as int?) ?? 0).toString().split('.').first),
                      line('Переподключения', '${d["reconnects"] ?? 0}'),
                      line('Смена сети', _time(d['lastChange'])),
                      line('Восстановление', _time(d['lastRecovery'])),
                      const SizedBox(height: 8),
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                        ),
                        onPressed: canCheck ? () => action('check') : null,
                        icon: const Icon(Icons.network_check),
                        label: const Text('Проверить соединение', textAlign: TextAlign.center),
                      ),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                        ),
                        onPressed: canCheck && d['ready'] != false && status != 'recovering'
                            ? () => action('reconnect')
                            : null,
                        child: const Text('Переподключить VPN', textAlign: TextAlign.center),
                      ),
                    ]),
                    box('Сеть телефона', [
                      line(
                        'Подключение',
                        const {
                              'wifi': 'Wi-Fi',
                              'cellular': 'Мобильная сеть',
                              'ethernet': 'Ethernet',
                              'other': 'Другое',
                            }[d['transport']] ??
                            'Нет данных',
                      ),
                      line('Проверка Android', d['validated'] == true ? 'Сеть подтверждена' : 'Нет подтверждения'),
                      if (d['battery_exempt'] is bool)
                        line(
                          'Экономия батареи',
                          d['battery_exempt'] == true ? 'Без ограничений' : 'Возможны ограничения',
                        ),
                      if (wifi) ...[
                        line('Диапазон', _band(freq)),
                        line('Частота', _fmt(freq, 'МГц')),
                        line('Канал', _ch(freq)?.toString() ?? '—'),
                        line('Сигнал', d['rssi'] != null ? '${d["rssi"]} дБм' : '—'),
                        line('Скорость линии Wi-Fi', _fmt(d['rate'], 'Мбит/с')),
                        if (d['ssid'] != null) line('Сеть', d['ssid'] as String),
                        if (d['bssid'] != null) line('Точка', d['bssid'] as String),
                        if (d['ssid'] == null)
                          const Text('Имя сети и точка скрыты Android или выключена расширенная диагностика.'),
                      ],
                      line('Адреса', [if (d['v4'] == true) 'IPv4', if (d['v6'] == true) 'IPv6'].join('  ')),
                      line('MTU', _fmt(d['mtu'], 'байт')),
                      if (speed != null) line('Загрузка', '$speed Мбит/с'),
                      if (speed != null) const Text('Через прокси Most · выход неизвестен'),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                        ),
                        onPressed: !busy && status == 'ok' ? () => action('speed') : null,
                        child: const Text('Проверить скорость'),
                      ),
                    ]),
                    box('Журнал восстановления', [
                      if (records.isEmpty) const Text('Пока нет событий'),
                      for (final row in records.take(12))
                        if (row.length > 14)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 5),
                            child: Text(
                              _time(int.tryParse(row.substring(0, 13))) + '  ' + _describe(row.substring(14)),
                            ),
                          ),
                      TextButton.icon(
                        onPressed: busy ? null : () => action('export'),
                        icon: const Icon(Icons.article_outlined),
                        label: const Text('Отчёт о соединении'),
                      ),
                    ]),
                  ] else ...[
                    box('Если VPN не запускается', [
                      Text(canRepair
                          ? 'Можно сбросить кэш последнего запуска. Подписки и настройки сохранятся.'
                          : 'Для восстановления кэша сначала отключите VPN.'),
                      const SizedBox(height: 8),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12)),
                        onPressed: busy || !canRepair ? null : () => action('repair_cache'),
                        child: const Text('Восстановить работу VPN', textAlign: TextAlign.center),
                      ),
                    ]),
                    box('Защита при обрыве', [
                      line('Постоянная VPN', _yes(d['always'])),
                      line('Блокировка Android', _yes(d['lockdown'])),
                      const Text(
                        'Для защиты при остановке Most включите обе опции в настройках VPN Android. В этом режиме при выключении VPN интернет останется заблокирован. Исключённые приложения могут потерять доступ.',
                      ),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                        ),
                        onPressed: () => action('vpn_settings'),
                        child: const Text('Открыть настройки VPN'),
                      ),
                    ]),
                    box('Восстановление', [
                      toggle(
                        'most_recover',
                        'Восстанавливать VPN',
                        true,
                        'После повторных ошибок Most приостановит доступ приложений. При выключенной автоматике потребуется переподключение вручную.',
                      ),
                      toggle('most_checks', 'Проверять при смене сети', true),
                      toggle(
                        'most_resume',
                        'Запуск после перезагрузки',
                        true,
                        'Если VPN был включён. Системный режим постоянной VPN имеет приоритет.',
                      ),
                      toggle(
                        'most_slow',
                        'Реагировать на замедление',
                        false,
                        'Экспериментально. Учитываем несколько медленных ответов HTTPS.',
                      ),
                      toggle(
                        'most_details',
                        'Подробности Wi-Fi',
                        false,
                        'Доступные идентификаторы видны только на этом экране.',
                      ),
                    ]),
                  ],
                ],
              ),
      ),
    );
  }
}

String _describe(String original) {
  var item = original;
  for (final pair in const {
    'cache detected': 'Обнаружена ошибка кэша VPN',
    'cache isolated': 'Старый кэш VPN сохранён отдельно',
    'cache missing': 'Кэш VPN отсутствует',
    'cache failed': 'Сбой восстановления кэша. Отключите VPN и откройте вкладку «Защита».',
    'cache repeated': 'Ошибка кэша повторилась. Автоповторы остановлены. Сохраните отчёт.',
    'preflight ': 'Доступно по TCP · ',
    'route switch': 'Проверяем другой сервер',
    'route confirmed': 'Новый маршрут проверен',
    'route exhausted': 'Нет подтверждённого маршрута',
    'service reset': 'Повторный запуск сетевой службы',
    'selector ': 'Выбор сервера · ',
    'port-busy': 'локальный порт занят',
    'rules': 'не загрузились правила',
    'rpc-': 'код связи с ядром ',
    'network wifi': 'Сеть Wi-Fi',
    'network none': 'Нет сети',
    'network cellular': 'Мобильная сеть',
    'network ethernet': 'Ethernet',
    'network other': 'Другая сеть',
    'restart-failed': 'Ошибка перезапуска',
    'verified': 'Связь восстановлена',
    'HEALTHY': 'Связь есть',
    'CONFIRM': 'Повторная проверка',
    'REFRESH': 'Обновление транспорта',
    'RESTART': 'Переподключение',
    'HOLD': 'Пауза до повтора',
    'service stopped': 'Служба остановлена',
    'rebuild': 'Полный запуск ядра',
    'probe refused': 'Прокси отклонил соединение',
    'probe timeout': 'Истекло время проверки',
    'probe ': 'Проверка · ',
    'profile ': 'Профиль · ',
    'guard ': 'Блокировка · ',
    'restart ': 'Перезапуск · ',
    'tun ': 'Интерфейс VPN · ',
    'setup ': 'Подготовка ядра · ',
    'close ': 'Остановка ядра · ',
    'core-': 'код ядра ',
    'timeout': 'тайм-аут',
    'failed': 'ошибка',
    'refused': 'соединение отклонено',
    'permission': 'нет разрешения',
    ' network': ' сеть недоступна',
    ' io': ' ошибка ввода-вывода',
    '-1ms': '',
    'ms': ' мс',
    'start ': 'Старт · ',
    'timer ': 'Фон · ',
    'check ': 'Проверка · ',
    'link ': 'Сеть · ',
    'retry ': 'Повтор · ',
    'wake ': 'Экран · ',
    'manual ': 'Вручную · ',
  }.entries) {
    item = item.replaceAll(pair.key, pair.value);
  }
  return item;
}

class RoutesPage extends ConsumerStatefulWidget {
  const RoutesPage({super.key});
  @override
  ConsumerState<RoutesPage> createState() => _Routes();
}

class _Routes extends ConsumerState<RoutesPage> {
  var query = '';
  var working = false;
  late final apps = mostChannel
      .invokeMethod<String>('get_installed_packages')
      .then((s) => (jsonDecode(s!) as List).cast<Map<String, dynamic>>());
  Future<void> save(String app, String? identity) async {
    if (working ||
        ref.read(strictModeOperationBusyProvider) ||
        ref.read(healthProvider).valueOrNull?['active'] == true ||
        ref.read(connectionNotifierProvider).valueOrNull is! Disconnected)
      return;
    final lock = ref.read(strictModeOperationBusyProvider.notifier);
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    working = true;
    lock.state = true;
    try {
      var updated = const AppRoutes();
      if (app.isNotEmpty) {
        final previous = AppRoutes.read(prefs.getString(AppRoutes.key));
        final profile = ref.read(activeProfileProvider).valueOrNull;
        final pins = {...previous.pins};
        if (identity == null) {
          pins.remove(app);
        } else {
          if (profile == null || (pins.isNotEmpty && previous.profile != profile.id))
            throw StateError('Сбросьте правила старого профиля');
          final pin = ref.read(strictModeProvider);
          if (pin.enabled && pin.identity != identity) throw StateError('Выбран другой сервер в строгом режиме');
          pins[app] = identity;
        }
        if (pins.isNotEmpty) updated = AppRoutes(identity == null ? previous.profile : profile!.id, pins);
      }
      if (!await prefs.setString(AppRoutes.key, updated.pins.isEmpty ? '' : updated.encode()))
        throw StateError('Ошибка сохранения');
    } catch (e) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e is StateError ? e.message : 'Не удалось сохранить')));
    } finally {
      lock.state = false;
      working = false;
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final choices = ref.watch(strictServerCatalogProvider);
    final servers = choices.valueOrNull ?? <StrictServerChoice>[];
    final enabled =
        ref.watch(healthProvider).valueOrNull?['active'] != true &&
        ref.watch(connectionNotifierProvider).valueOrNull is Disconnected &&
        !ref.watch(strictModeOperationBusyProvider);
    AppRoutes saved;
    try {
      saved = AppRoutes.read(ref.read(sharedPreferencesProvider).requireValue.getString(AppRoutes.key));
    } catch (_) {
      return Center(
        child: TextButton(
          onPressed: enabled ? () => save('', null) : null,
          child: const Text('Сбросить повреждённые правила'),
        ),
      );
    }
    final rules = saved.pins;
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: apps,
      builder: (context, snapshot) {
        if (snapshot.hasError) return const Center(child: Text('Список приложений недоступен'));
        if (!snapshot.hasData) return const Center(child: CircularProgressIndicator());
        final names = {for (final a in snapshot.data!) a['package-name'] as String: a['name'] as String};
        final ids = {
          ...rules.keys,
          ...names.keys,
        }.where((id) => ('$id ' + (names[id] ?? '')).toLowerCase().contains(query)).toList();
        return ListView.builder(
          padding: const EdgeInsets.all(16),
          itemCount: ids.length + 1,
          itemBuilder: (c, i) {
            if (i == 0)
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    enabled
                        ? 'Выберите сервер для приложения. Нужен Android 10+ без исключений VPN.'
                        : 'Отключите VPN, чтобы изменить назначения.',
                  ),
                  const SizedBox(height: 8),
                  if (choices.hasError || (!choices.isLoading && servers.isEmpty))
                    const Text('Нет серверов. Проверьте профиль и обновите подписку.'),
                  if (rules.isNotEmpty)
                    TextButton(
                      onPressed: enabled
                          ? () async {
                              final ok = await showDialog<bool>(
                                context: context,
                                builder: (c) => AlertDialog(
                                  title: const Text('Сбросить все назначения?'),
                                  actions: [
                                    TextButton(onPressed: () => Navigator.pop(c), child: const Text('Отмена')),
                                    TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Сбросить')),
                                  ],
                                ),
                              );
                              if (ok == true && mounted) await save('', null);
                            }
                          : null,
                      child: Text('Сбросить назначения (${rules.length})'),
                    ),
                  TextField(
                    decoration: const InputDecoration(hintText: 'Поиск', prefixIcon: Icon(Icons.search)),
                    onChanged: (s) => setState(() => query = s.trim().toLowerCase()),
                  ),
                ],
              );
            final id = ids[i - 1];
            final target = servers.where((s) => s.identity == rules[id]).firstOrNull;
            return ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(names[id] ?? id),
              subtitle: Text(target?.label ?? (rules.containsKey(id) ? 'Сервер недоступен' : id)),
              trailing: Icon(target == null ? Icons.chevron_right : Icons.push_pin_outlined),
              onTap: !enabled
                  ? null
                  : () async {
                      final choice = await showModalBottomSheet<String>(
                        context: context,
                        showDragHandle: true,
                        useSafeArea: true,
                        builder: (c) => SafeArea(
                          child: ListView(
                            shrinkWrap: true,
                            children: [
                              ListTile(title: Text(names[id] ?? id), subtitle: Text(id)),
                              ListTile(
                                leading: const Icon(Icons.public),
                                title: const Text('Общие правила'),
                                onTap: () => Navigator.pop(c, ''),
                              ),
                              for (final s in servers)
                                ListTile(
                                  leading: Icon(s.identity == rules[id] ? Icons.check_circle : Icons.dns_outlined),
                                  title: Text(s.label),
                                  onTap: () => Navigator.pop(c, s.identity),
                                ),
                            ],
                          ),
                        ),
                      );
                      if (mounted && choice != null) await save(id, choice.isEmpty ? null : choice);
                    },
            );
          },
        );
      },
    );
  }
}
