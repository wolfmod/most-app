// Codex (OpenAI) — 22.12.2026
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/features/diagnostics/diagnostic_report.dart';
import 'package:hiddify/features/diagnostics/most_diagnostics_provider.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:share_plus/share_plus.dart';

const _channel = MethodChannel('com.hiddify.app/platform');

Future<void> openDiagnosticsReport(BuildContext context, WidgetRef ref) async {
  try {
    final info = ref.read(appInfoProvider).valueOrNull;
    final lines = await ref.read(mostDiagnosticsProvider).journal.readLines();
    Map<String, dynamic>? state;
    try {
      state = await _channel.invokeMapMethod<String, dynamic>('most_status').timeout(const Duration(seconds: 2));
    } catch (_) {
      /* The local journal is also useful without a running service. */
    }
    final report = DiagnosticReport(
      lines,
      state ?? {},
      DateTime.now().toUtc(),
      version: info == null ? null : '${info.version}+${info.buildNumber}',
      core: const String.fromEnvironment('MOST_CORE_VERSION'),
    );
    if (context.mounted) {
      await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ReportPage(report: report)));
    }
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Не удалось прочитать журнал Most')));
    }
  }
}

class ReportPage extends StatefulWidget {
  const ReportPage({required this.report, super.key});
  final DiagnosticReport report;
  @override
  State<ReportPage> createState() => _ReportPageState();
}

class _ReportPageState extends State<ReportPage> {
  ReportPeriod period = ReportPeriod.session;
  bool busy = false;
  void note(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> action(String command, List<String> lines) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      final text = lines.join('\n');
      if (command == 'view') {
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (context) => Scaffold(
              appBar: AppBar(
                title: const Text('Текст отчёта'),
                actions: [
                  IconButton(
                    tooltip: 'Копировать весь текст',
                    icon: const Icon(Icons.copy_rounded),
                    onPressed: () async {
                      try {
                        await Clipboard.setData(ClipboardData(text: text));
                        note('Отчёт скопирован');
                      } catch (_) {
                        note('Не удалось скопировать отчёт');
                      }
                    },
                  ),
                ],
              ),
              body: SafeArea(
                child: SelectionArea(
                  child: ListView.separated(
                    padding: const EdgeInsets.all(16),
                    itemCount: lines.length,
                    separatorBuilder: (_, _) => const Divider(height: 24),
                    itemBuilder: (_, i) => Text(lines[i], style: const TextStyle(fontSize: 13, height: 1.5)),
                  ),
                ),
              ),
            ),
          ),
        );
      } else if (command == 'copy') {
        await Clipboard.setData(ClipboardData(text: text));
        note('Отчёт скопирован');
      } else if (command == 'save') {
        final saved = await _channel.invokeMethod<bool>('most_save_report', {
          'bytes': Uint8List.fromList(utf8.encode(text)),
        });
        note(saved == true ? 'Отчёт сохранён в выбранной папке' : 'Сохранение отменено');
      } else {
        final result = await Share.shareXFiles(
          [XFile.fromData(Uint8List.fromList(utf8.encode(text)), mimeType: 'text/plain')],
          fileNameOverrides: ['Most-${widget.report.now.millisecondsSinceEpoch}.txt'],
        );
        if (result.status == ShareResultStatus.unavailable) note('Не удалось открыть меню отправки');
      }
    } catch (_) {
      note(switch (command) {
        'save' => 'Не удалось записать файл. Выберите другую папку.',
        'copy' => 'Не удалось скопировать отчёт',
        _ => 'Не удалось открыть отчёт',
      });
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final lines = widget.report.lines(period);
    final time = widget.report.now.toLocal().toString().substring(11, 16);
    return Scaffold(
      appBar: AppBar(title: const Text('Отчёт о соединении', style: TextStyle(fontSize: 18))),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
          children: [
            Text('Период', style: theme.textTheme.titleMedium),
            const SizedBox(height: 10),
            DropdownButtonFormField<ReportPeriod>(
              initialValue: period,
              itemHeight: null,

              isExpanded: true,
              decoration: const InputDecoration(
                border: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(16))),
              ),
              items: [
                for (final p in ReportPeriod.values)
                  DropdownMenuItem(
                    value: p,
                    child: Text(p.label, style: const TextStyle(fontSize: 15)),
                  ),
              ],
              onChanged: busy ? null : (v) => setState(() => period = v ?? period),
            ),
            const SizedBox(height: 12),
            Text(
              'Снимок на $time  ·  Событий: ${lines.length - 2}',
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.primary),
            ),
            const SizedBox(height: 8),
            Text(
              lines.length == 2
                  ? 'За этот период есть только состояние на момент выгрузки. Можно выбрать другой период.'
                  : 'Если уже переподключились после сбоя, выберите «Последний час».',
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 20),
            Material(
              color: theme.colorScheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(18),
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  for (final (key, icon, label, detail) in const [
                    ('view', Icons.article_outlined, 'Посмотреть отчёт', 'Открыть текст в Most'),
                    ('copy', Icons.copy_rounded, 'Копировать', 'Весь отчёт в буфер обмена'),
                    ('save', Icons.download_rounded, 'Сохранить', 'Выбрать папку для файла TXT'),
                    ('share', Icons.share_outlined, 'Поделиться', 'Отправить файл через приложение'),
                  ])
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                      leading: Icon(icon, color: theme.colorScheme.primary),
                      title: Text(label),
                      subtitle: Text(detail),
                      onTap: busy ? null : () => action(key, lines),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 20),
            Text(
              'В отчёте есть время событий, тип сети и коды ошибок. Адреса серверов, ключи и названия сетей исключены.',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }
}
