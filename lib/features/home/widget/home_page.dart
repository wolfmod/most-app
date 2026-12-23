import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:go_router/go_router.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/core/router/bottom_sheets/bottom_sheets_notifier.dart';
import 'package:hiddify/core/theme/most_palette.dart';
import 'package:hiddify/features/app_update/data/self_update_service.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/diagnostics/connection_page.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/active/active_proxy_notifier.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/features/strict_mode/strict_mode_panel.dart';
import 'package:hiddify/gen/assets.gen.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

bool get _android => defaultTargetPlatform == TargetPlatform.android;

enum _PendingAction {
  connect('Подключаем…'),
  disconnect('Отключаем…'),
  reconnect('Переподключаем…');

  const _PendingAction(this.label);
  final String label;
}

/// Главный экран.
///
/// Компоновка сознательно отличается от апстрима: там карточка профиля сверху
/// и круглая кнопка по центру. Здесь — вертикальная история сверху вниз:
/// крупный статус, знак-индикатор, карточка сервера и широкая кнопка действия
/// внизу, у большого пальца.
class HomePage extends HookConsumerWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;
    final connection = ref.watch(connectionNotifierProvider);
    final activeProfile = ref.watch(activeProfileProvider);

    final status = connection.valueOrNull;
    final native = _android ? ref.watch(healthProvider).valueOrNull : null;
    final active = native?['active'] == true;
    final isConnected = active || (status?.isConnected ?? false);
    final pending = useState<_PendingAction?>(null);
    final action =
        pending.value ??
        (status is Disconnecting
            ? _PendingAction.disconnect
            : !active && status is Connecting
            ? _PendingAction.connect
            : null);
    final isBusy = action != null || (!active && connection.isLoading);

    Future<void> submit(_PendingAction request) async {
      // Guard immediately, including taps arriving before the next frame.
      if (pending.value != null || isBusy) return;
      pending.value = request;
      try {
        await WidgetsBinding.instance.endOfFrame;
        if (!context.mounted) return;
        final notifier = ref.read(connectionNotifierProvider.notifier);
        if (request == _PendingAction.reconnect) {
          await mostChannel.invokeMethod<void>('most_reconnect');
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Запрошено переподключение')));
          }
        } else {
          // A service event can arrive between the tap and the first frame.
          // Never turn a requested stop into a start, or vice versa.
          final now = ref.read(connectionNotifierProvider).valueOrNull;
          final running = _android && ref.read(healthProvider).valueOrNull?['active'] == true;
          if (request == _PendingAction.disconnect) {
            if (running || active) {
              await notifier.stopNativeSession();
            } else if (now is Connected) {
              await notifier.toggleConnection();
            }
          } else if (!running && (now == null || now is Disconnected)) {
            await notifier.toggleConnection();
          }
        }
      } on Exception {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Не удалось выполнить команду VPN')));
        }
      } finally {
        if (context.mounted) {
          if (_android) ref.invalidate(healthProvider);
          pending.value = null;
        }
      }
    }

    // Раз в сутки тихо смотрим, не вышла ли новая версия: магазина у нас нет,
    // человек иначе так и останется на старой сборке.
    useEffect(() {
      Future.microtask(() async {
        final update = await ref.read(selfUpdateServiceProvider.notifier).checkDaily();
        if (update == null || !context.mounted) return;
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text('Доступна версия ${update.version}'),
            content: const Text('Скачать и установить? Система попросит подтвердить установку.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Позже')),
              FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Обновить')),
            ],
          ),
        );
        if (confirmed == true) {
          await ref.read(selfUpdateServiceProvider.notifier).downloadAndInstall(update);
        }
      });
      return null;
    }, const []);

    final health = _android && isConnected
        ? (native?['guard'] == true ? 'blocked' : (native?['stage'] as String?) ?? 'checking')
        : null;
    final accent = isBusy
        ? MostPalette.connecting
        : health != null && health != 'ok'
        ? (['blocked', 'failed'].contains(health) ? theme.colorScheme.error : MostPalette.connecting)
        : isConnected
        ? MostPalette.connected
        : theme.colorScheme.onSurfaceVariant;

    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final content = Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _TopBar(profileName: activeProfile.valueOrNull?.name),
                  const Gap(12),
                  _StatusHeadline(health: health, isConnected: isConnected, action: action, accent: accent),
                  const Spacer(),
                  _Emblem(accent: accent, active: isConnected && (health == null || health == "ok"), busy: isBusy),
                  const Spacer(),
                  const _ServerCard(),
                  if (_android) ...[
                    const Gap(12),
                    StrictModePanel(nativeActive: active, commandPending: action != null),
                  ],
                  if (active && health != 'ok') ...[
                    const Gap(12),
                    FilledButton(
                      onPressed: isBusy || native?['ready'] != true || native?['stage'] == 'recovering'
                          ? null
                          : () => submit(_PendingAction.reconnect),
                      child: const Text('Переподключить VPN'),
                    ),
                  ],
                  const Gap(16),
                  _ActionButton(
                    isConnected: isConnected,
                    isBusy: isBusy,
                    action: action,
                    onPressed: () => submit(isConnected ? _PendingAction.disconnect : _PendingAction.connect),
                  ),
                  const Gap(12),
                  Text(
                    action != null
                        ? 'Команда принята. Дождитесь завершения.'
                        : active && health != 'ok'
                        ? (native?['ready'] != true
                              ? 'Проверим связь при появлении сети'
                              : 'Подробности доступны в диагностике')
                        : isConnected
                        ? (_android
                              ? 'Прямые маршруты работают по вашим правилам'
                              : 'Весь трафик идёт через выбранный сервер')
                        : 'Нажмите, чтобы включить защищённое соединение',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                  const Gap(8),
                  Semantics(label: t.pages.home.quickSettings, child: const SizedBox.shrink()),
                ],
              );
              if (!_android) return content;
              return SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: constraints.maxHeight),
                  child: IntrinsicHeight(child: content),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _TopBar extends ConsumerWidget {
  const _TopBar({this.profileName});

  final String? profileName;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);

    return Row(
      children: [
        Assets.images.logo.image(height: 26),
        const Gap(10),
        Expanded(
          child: Text(
            Constants.appName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800, letterSpacing: .2),
          ),
        ),
        if (_android)
          IconButton(
            tooltip: 'Связь и маршруты',
            icon: const Icon(Icons.monitor_heart_outlined),
            onPressed: () {
              final proxy = ref.read(activeProxyNotifierProvider).valueOrNull;
              final name = proxy?.tagDisplay ?? 'Не выбран';
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => ConnectionPage(server: name.contains('→') ? 'Автовыбор' : name),
                ),
              );
            },
          ),
        IconButton(
          tooltip: 'Профили',
          icon: const Icon(Icons.swap_horiz_rounded),
          onPressed: () => ref.read(bottomSheetsNotifierProvider.notifier).showProfilesOverview(),
        ),
        IconButton(
          tooltip: 'Быстрые настройки',
          icon: const Icon(Icons.tune_rounded),
          onPressed: () => ref.read(bottomSheetsNotifierProvider.notifier).showQuickSettings(),
        ),
        IconButton(
          tooltip: 'Настройки',
          icon: const Icon(Icons.settings_rounded),
          onPressed: () => context.goNamed('settings'),
        ),
      ],
    );
  }
}

class _StatusHeadline extends StatelessWidget {
  final String? health;
  const _StatusHeadline({required this.health, required this.isConnected, required this.action, required this.accent});

  final bool isConnected;
  final _PendingAction? action;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    final title =
        action?.label ??
        (health != null
            ? (stageNames[health] ?? 'Проверка связи…')
            : isConnected
            ? (_android ? 'VPN включён' : 'Соединение защищено')
            : 'Защита выключена');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
            ),
            const Gap(8),
            Text(
              action != null
                  ? (action == _PendingAction.disconnect ? 'ОТКЛЮЧЕНИЕ' : 'ПОДКЛЮЧЕНИЕ')
                  : health != null && health != 'ok'
                  ? 'КОНТРОЛЬ СВЯЗИ'
                  : isConnected
                  ? 'ПОДКЛЮЧЕНО'
                  : 'ОТКЛЮЧЕНО',
              style: theme.textTheme.labelSmall?.copyWith(
                color: accent,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.4,
              ),
            ),
          ],
        ),
        const Gap(6),
        Text(title, style: theme.textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w800, height: 1.15)),
      ],
    );
  }
}

/// Знак приложения как индикатор состояния: мягкое свечение вокруг него
/// меняет цвет вместе со статусом. Заменяет собой круглую кнопку апстрима.
class _Emblem extends StatelessWidget {
  const _Emblem({required this.accent, required this.active, required this.busy});

  final Color accent;
  final bool active;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOut,
        width: 208,
        height: 208,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: accent.withValues(alpha: active ? .55 : .28), width: 1.5),
          gradient: RadialGradient(
            colors: [
              accent.withValues(alpha: active ? .24 : .12),
              accent.withValues(alpha: 0),
            ],
            stops: const [0.5, 1],
          ),
        ),
        child: Center(
          child: SizedBox(
            width: 104,
            height: 104,
            child: Opacity(opacity: active ? 1 : .8, child: Assets.images.logo.image()),
          ),
        ),
      ),
    );
  }
}

/// Карточка выбранного сервера. Тап открывает список серверов.
class _ServerCard extends ConsumerWidget {
  const _ServerCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final activeProxy = ref.watch(activeProxyNotifierProvider);
    final group = ref.watch(proxiesOverviewNotifierProvider).valueOrNull;

    final proxy = activeProxy.valueOrNull;
    final delay = proxy?.urlTestDelay ?? 0;

    // Активным может быть либо конкретный сервер, либо группа-балансировщик.
    // Её техническое имя («balance → round-robin») человеку ничего не говорит,
    // поэтому для группы пишем «Автовыбор», а для сервера — его название.
    final selectedTag = group?.selected ?? '';
    final selected = group?.items.where((e) => e.tag == selectedTag).firstOrNull;

    final isBalancer =
        (selected?.type ?? '').toLowerCase().contains('balancer') ||
        (selected == null && (proxy?.tagDisplay ?? '').contains('→'));

    final String name;
    if (selected != null && !isBalancer) {
      name = selected.tagDisplay;
    } else if (isBalancer) {
      name = 'Автовыбор сервера';
    } else if (proxy?.tagDisplay.isNotEmpty ?? false) {
      name = proxy!.tagDisplay;
    } else {
      name = 'Сервер не выбран';
    }

    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () => context.goNamed('proxies'),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: theme.colorScheme.primary.withValues(alpha: .14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(Icons.public_rounded, size: 20, color: theme.colorScheme.primary),
              ),
              const Gap(12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    Text(
                      delay > 0 && delay < 65000
                          ? (isBalancer ? 'быстрейший из доступных · $delay мс' : 'отклик $delay мс')
                          : 'нажмите, чтобы выбрать',
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right_rounded, color: theme.colorScheme.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );
  }
}

/// Основное действие. Широкая кнопка внизу — попадать по ней одной рукой
/// удобнее, чем по круглой в середине экрана.
class _ActionButton extends StatelessWidget {
  const _ActionButton({required this.isConnected, required this.isBusy, required this.action, required this.onPressed});

  final bool isConnected;
  final bool isBusy;
  final _PendingAction? action;
  final Future<void> Function() onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return SizedBox(
      height: 58,
      child: FilledButton(
        onPressed: isBusy ? null : () => onPressed(),
        style: FilledButton.styleFrom(
          disabledBackgroundColor: theme.colorScheme.primaryContainer,
          disabledForegroundColor: theme.colorScheme.onPrimaryContainer,
          backgroundColor: isConnected ? theme.colorScheme.surfaceContainerHighest : theme.colorScheme.primary,
          foregroundColor: isConnected ? theme.colorScheme.onSurface : theme.colorScheme.onPrimary,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          textStyle: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
        ),
        child: isBusy
            ? Semantics(
                liveRegion: true,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 21,
                      height: 21,
                      child: CircularProgressIndicator(strokeWidth: 2.4, color: theme.colorScheme.onPrimaryContainer),
                    ),
                    const Gap(10),
                    Flexible(
                      child: FittedBox(fit: BoxFit.scaleDown, child: Text(action?.label ?? 'Проверяем…')),
                    ),
                  ],
                ),
              )
            : Text(isConnected ? 'Отключить' : 'Подключить'),
      ),
    );
  }
}
