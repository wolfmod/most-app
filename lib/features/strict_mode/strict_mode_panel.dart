// Codex (OpenAI) — 12.11.2026
import 'package:flutter/material.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/strict_mode/strict_mode_provider.dart';
import 'package:hiddify/features/strict_mode/strict_server_policy.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

class StrictModePanel extends ConsumerStatefulWidget {
  const StrictModePanel({this.nativeActive = false, this.commandPending = false, super.key});
  final bool nativeActive;
  final bool commandPending;
  @override
  ConsumerState<StrictModePanel> createState() => _StrictModePanelState();
}

class _StrictModePanelState extends ConsumerState<StrictModePanel> {
  bool saving = false;

  Future<void> update(bool enabled, {StrictServerChoice? choice}) async {
    if (saving || widget.nativeActive || widget.commandPending) return;
    setState(() => saving = true);
    try {
      final old = ref.read(strictModeProvider);
      final profile = ref.read(activeProfileProvider).valueOrNull;
      await ref
          .read(strictModeProvider.notifier)
          .save(
            StrictModeState(
              enabled: enabled,
              profileId: choice == null ? old.profileId : profile?.id,
              identity: choice?.identity ?? old.identity,
              label: choice?.label ?? old.label,
            ),
          );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              error is StateError ? error.message : 'Не удалось изменить режим. Обновите подписку и повторите.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Future<void> chooseServer() async {
    try {
      ref.invalidate(strictServerCatalogProvider);
      final choices = await ref.read(strictServerCatalogProvider.future);
      if (!mounted) return;
      if (choices.isEmpty) throw StateError('В подписке нет подходящих VLESS TCP/gRPC серверов. Обновите подписку.');
      final pin = ref.read(strictModeProvider);
      final choice = await showDialog<StrictServerChoice>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Сервер строгого режима'),
          content: SizedBox(
            width: double.maxFinite,
            height: MediaQuery.sizeOf(context).height * .45,
            child: ListView.builder(
              itemCount: choices.length,
              itemBuilder: (context, index) {
                final item = choices[index];
                return ListTile(
                  title: Text(item.label),
                  selected: pin.identity == item.identity,
                  trailing: pin.identity == item.identity ? const Icon(Icons.check_rounded) : null,
                  onTap: () => Navigator.pop(context, item),
                );
              },
            ),
          ),
          actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена'))],
        ),
      );
      if (choice != null && mounted) await update(true, choice: choice);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Не удалось прочитать серверы. Обновите подписку и повторите.')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final pin = ref.watch(strictModeProvider);
    final profile = ref.watch(activeProfileProvider).valueOrNull;
    final choices = ref.watch(strictServerCatalogProvider);
    final connection = ref.watch(connectionNotifierProvider).valueOrNull;
    final busy = saving || widget.commandPending || ref.watch(strictModeOperationBusyProvider);
    final canEdit = !widget.nativeActive && connection is Disconnected && !busy;
    final available =
        profile != null &&
        pin.profileId == profile.id &&
        choices.valueOrNull?.where((c) => c.identity == pin.identity).length == 1;
    final missing = pin.enabled && choices.hasValue && !available;
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: MergeSemantics(
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Строгий режим'),
                        Text(
                          pin.enabled ? (pin.label ?? 'Выберите сервер') : 'Автоматический выбор серверов',
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: pin.enabled,
                    onChanged: canEdit
                        ? (value) async {
                            if (value && !available) {
                              await chooseServer();
                            } else {
                              await update(value);
                            }
                          }
                        : null,
                  ),
                ],
              ),
            ),
          ),
          if (missing)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                'Закреплённый сервер не найден. Автозамена запрещена — выберите сервер заново.',
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(
              pin.enabled
                  ? 'Только этот VPN; прямые маршруты сохранены. Запуск — из Most: плитка и автозапуск в строгом режиме пока недоступны.'
                  : 'Включите, чтобы закрепить один сервер без автоматической замены.',
              style: theme.textTheme.bodySmall,
            ),
          ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              style: TextButton.styleFrom(foregroundColor: theme.colorScheme.onSurface),
              icon: const Icon(Icons.lock_outline_rounded),
              label: Text(canEdit ? 'Выбрать сервер' : (busy ? 'Подождите…' : 'Сначала отключите VPN')),
              onPressed: canEdit ? chooseServer : null,
            ),
          ),
        ],
      ),
    );
  }
}
