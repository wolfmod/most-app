// Codex (OpenAI) — 23.12.2026
import 'package:drift_dev/api/migrations_native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/db/db.dart';
import 'package:hiddify/features/profile/data/profile_data_mapper.dart';
import 'package:hiddify/features/profile/data/profile_data_source.dart';

import 'drift/db/generated/schema.dart';

void main() {
  for (final version in [4, 5]) {
    test('repair incomplete v$version, update active subscription, preserve other rows and reopen', () async {
      final schema = await SchemaVerifier(GeneratedHelper()).schemaAt(4);
      final raw = schema.rawDatabase;
      addTearDown(raw.dispose);
      raw.execute(
        "INSERT INTO profile_entries (id,type,active,name,url,last_update) "
        "VALUES ('one','remote',1,'Most','https://example.invalid/sub/test','2026-12-22T15:00:00Z'), "
        "('two','local',0,'Backup',NULL,'2026-12-22T14:00:00Z')",
      );
      raw.execute('ALTER TABLE profile_entries ADD COLUMN populated_headers TEXT');
      raw.execute("UPDATE profile_entries SET populated_headers = '{}' WHERE id = 'one'");
      raw.execute('PRAGMA user_version = $version');

      final db = Db(schema.newConnection());
      final dao = ProfileDao(db);
      final old = (await dao.getById('one'))!.toEntity();
      expect(old.active, isTrue);
      expect(old.populatedHeaders, isEmpty);
      await dao.edit('one', old.copyWith(name: 'Updated', profileOverride: '{}').toUpdateEntry());
      expect((await dao.getById('one'))!.profileOverride, '{}');
      await db.close();

      final reopened = Db(schema.newConnection());
      final again = ProfileDao(reopened);
      expect((await again.getById('one'))!.name, 'Updated');
      expect((await again.getById('one'))!.active, isTrue);
      expect((await again.getById('one'))!.url, 'https://example.invalid/sub/test');
      expect((await again.getById('two'))!.name, 'Backup');
      expect(await reopened.select(reopened.appProxyEntries).get(), isEmpty);
      expect(raw.select('PRAGMA integrity_check').single.values.first, 'ok');
      await reopened.close();
    });
  }

  test('preserve existing override and app assignments in v5', () async {
    final schema = await SchemaVerifier(GeneratedHelper()).schemaAt(5);
    final raw = schema.rawDatabase;
    addTearDown(raw.dispose);
    raw.execute(
      "INSERT INTO profile_entries (id,type,active,name,last_update,profile_override,user_override)"
      " VALUES ('one','local',1,'Local','2026-12-22T15:00:00Z','{}','{}')",
    );
    raw.execute("INSERT INTO app_proxy_entries (mode,pkg_name,flags) VALUES ('include','example.client',1)");
    final db = Db(schema.newConnection());
    final row = (await ProfileDao(db).getById('one'))!;
    expect(row.profileOverride, '{}');
    expect(row.userOverride, '{}');
    expect(raw.select('SELECT flags FROM app_proxy_entries').single['flags'], 1);
    await db.close();
  });
}
