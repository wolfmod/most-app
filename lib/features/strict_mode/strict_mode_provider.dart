// Codex (OpenAI) — 12.11.2026
import 'dart:io';

import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/strict_mode/strict_server_policy.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

final strictModeOperationBusyProvider = StateProvider<bool>((ref) => false);

final strictModeProvider = StateNotifierProvider<StrictModeNotifier, StrictModeState>((ref) {
  return StrictModeNotifier(ref, ref.watch(sharedPreferencesProvider).requireValue);
});

final strictServerCatalogProvider = FutureProvider.autoDispose<List<StrictServerChoice>>((ref) async {
  final profile = await ref.watch(activeProfileProvider.future);
  if (profile == null) return [];
  final file = ref.watch(profilePathResolverProvider).file(profile.id);
  return StrictServerPolicy.catalog(await file.readAsString());
});

class StrictModeNotifier extends StateNotifier<StrictModeState> {
  StrictModeNotifier(this.ref, this.preferences) : super(StrictModeState.decode(preferences.getString(storageKey)));

  static const storageKey = 'most_android_strict_server_v1';
  final Ref ref;
  final SharedPreferences preferences;
  bool _saving = false;

  Future<void> save(StrictModeState next) async {
    if (!Platform.isAndroid) throw StateError('Этот режим пока доступен только на Android.');
    if (_saving || ref.read(strictModeOperationBusyProvider)) throw StateError('Дождитесь завершения операции.');
    _saving = true;
    ref.read(strictModeOperationBusyProvider.notifier).state = true;
    try {
      final connection = ref.read(connectionNotifierProvider).valueOrNull;
      if (connection is! Disconnected) throw StateError('Сначала отключите VPN, затем измените строгий режим.');
      if (next.enabled) {
        final profile = ref.read(activeProfileProvider).valueOrNull;
        ref.invalidate(strictServerCatalogProvider);
        final choices = await ref.read(strictServerCatalogProvider.future);
        if (profile == null ||
            next.profileId != profile.id ||
            choices.where((c) => c.identity == next.identity).length != 1) {
          throw StateError('Выберите доступный сервер текущего профиля.');
        }
      }
      // One persisted record prevents a partially saved pin/enabled pair.
      if (!await preferences.setString(storageKey, next.encode())) {
        throw StateError('Не удалось сохранить строгий режим. Настройка не изменена.');
      }
      state = next;
    } finally {
      _saving = false;
      ref.read(strictModeOperationBusyProvider.notifier).state = false;
    }
  }
}
