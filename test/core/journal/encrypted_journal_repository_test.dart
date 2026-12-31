import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dayfold/core/journal/encrypted_journal_repository.dart';
import 'package:dayfold/core/journal/journal_entry.dart';
import 'package:dayfold/core/vault/device_vault_key_store.dart';
import 'package:dayfold/core/vault/vault_database_session.dart';
import 'package:dayfold/core/vault/vault_recovery_service.dart';
import 'package:dayfold/core/vault/vault_session_manager.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const String vaultId = 'journal_repository_test_vault';
  const String passphrase = 'a test recovery phrase long enough';

  late Directory temporaryDirectory;
  late File databaseFile;
  late VaultRecoveryService recoveryService;
  late _MemorySecureKeyValueStore secureStore;
  late VaultSessionManager vaultSession;
  late VaultDatabaseSession databaseSession;
  late EncryptedJournalRepository repository;

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'dayfold-journal-repository-',
    );
    databaseFile = File('${temporaryDirectory.path}/journal.db');
    recoveryService = VaultRecoveryService();
    secureStore = _MemorySecureKeyValueStore();
    vaultSession = VaultSessionManager(
      recoveryService: recoveryService,
      deviceKeyStore: DeviceVaultKeyStore(keyValueStore: secureStore),
    );
    databaseSession = VaultDatabaseSession(
      databaseFile: databaseFile,
      vaultSession: vaultSession,
    );
    final envelope = await vaultSession.createVault(
      vaultId: vaultId,
      recoveryPassphrase: passphrase,
    );
    expect(envelope.vaultId, vaultId);
    await databaseSession.openForActiveVault();
    repository = EncryptedJournalRepository(
      databaseSession: databaseSession,
      vaultSession: vaultSession,
    );
  });

  tearDown(() async {
    if (databaseSession.isOpen || vaultSession.isUnlocked) {
      await databaseSession.lock();
    }
    if (await temporaryDirectory.exists()) {
      await temporaryDirectory.delete(recursive: true);
    }
  });

  test('creates, reads and updates an encrypted journal entry', () async {
    const String title = 'A private title 6e7a9c';
    const String body = 'A private journal body 4f3d2a';

    final created = await repository.createEntry(title: title, body: body);
    expect(created.title, title);
    expect(created.body, body);
    expect(created.revision, 1);

    final List<dynamic> encryptedRows = await databaseSession.database
        .select(databaseSession.database.journalEntries)
        .get();
    expect(encryptedRows, hasLength(1));
    expect(
      utf8.decode(
        encryptedRows.single.encryptedPayload as Uint8List,
        allowMalformed: true,
      ),
      isNot(contains(title)),
    );
    expect(
      utf8.decode(
        encryptedRows.single.encryptedPayload as Uint8List,
        allowMalformed: true,
      ),
      isNot(contains(body)),
    );

    final entries = await repository.listEntries();
    expect(entries, hasLength(1));
    expect(entries.single.title, title);
    expect(entries.single.body, body);

    final updated = await repository.updateEntry(
      entry: entries.single,
      title: 'Updated private title',
      body: 'Updated private body',
    );
    expect(updated.revision, 2);
    expect(updated.title, 'Updated private title');
    expect(updated.isDraft, isFalse);

    final reloaded = await repository.listEntries();
    expect(reloaded, hasLength(1));
    expect(reloaded.single.title, 'Updated private title');
    expect(reloaded.single.body, 'Updated private body');
    expect(reloaded.single.isDraft, isFalse);
  });

  test(
    'autosaves drafts as encrypted rows and completes them on Save',
    () async {
      const String title = 'A draft title';
      const String body = 'This draft should survive an interruption.';

      final JournalEntry draft = await repository.saveDraft(
        title: title,
        body: body,
      );

      expect(draft.isDraft, isTrue);
      expect(draft.revision, 1);

      final rawRows = await databaseSession.database
          .select(databaseSession.database.journalEntries)
          .get();
      expect(rawRows, hasLength(1));
      expect(rawRows.single.isDraft, isTrue);
      expect(
        utf8.decode(rawRows.single.encryptedPayload, allowMalformed: true),
        isNot(contains(title)),
      );
      expect(
        utf8.decode(rawRows.single.encryptedPayload, allowMalformed: true),
        isNot(contains(body)),
      );

      final List<JournalEntry> restored = await repository.listEntries();
      expect(restored, hasLength(1));
      expect(restored.single.isDraft, isTrue);
      expect(restored.single.title, title);
      expect(restored.single.body, body);

      await databaseSession.lock();
      expect(
        await databaseSession.unlockWithDeviceKey(vaultId: vaultId),
        isTrue,
      );
      repository = EncryptedJournalRepository(
        databaseSession: databaseSession,
        vaultSession: vaultSession,
      );

      final JournalEntry reopened = (await repository.listEntries()).single;
      expect(reopened.isDraft, isTrue);
      expect(reopened.title, title);
      expect(reopened.body, body);

      final JournalEntry completed = await repository.updateEntry(
        entry: reopened,
        title: 'Completed title',
        body: 'Completed body.',
      );
      expect(completed.isDraft, isFalse);
      expect(completed.revision, 2);

      final JournalEntry persisted = (await repository.listEntries()).single;
      expect(persisted.isDraft, isFalse);
      expect(persisted.title, 'Completed title');
      expect(persisted.body, 'Completed body.');
    },
  );

  test(
    'keeps entries available after locking and reopening the vault',
    () async {
      await repository.createEntry(
        title: 'Persistent entry',
        body: 'Saved before the application closed.',
      );
      await databaseSession.lock();

      expect(
        await databaseSession.unlockWithDeviceKey(vaultId: vaultId),
        isTrue,
      );
      repository = EncryptedJournalRepository(
        databaseSession: databaseSession,
        vaultSession: vaultSession,
      );

      final entries = await repository.listEntries();
      expect(entries, hasLength(1));
      expect(entries.single.title, 'Persistent entry');
    },
  );

  test(
    'deletes an entry from the visible journal without removing its row',
    () async {
      final entry = await repository.createEntry(
        title: 'Entry to delete',
        body: 'This entry should no longer appear in the list.',
      );

      await repository.deleteEntry(entryId: entry.id);

      expect(await repository.listEntries(), isEmpty);
      final rawRows = await databaseSession.database
          .select(databaseSession.database.journalEntries)
          .get();
      expect(rawRows, hasLength(1));
      expect(rawRows.single.isDeleted, isTrue);
    },
  );
}

final class _MemorySecureKeyValueStore implements SecureKeyValueStore {
  final Map<String, String> values = <String, String>{};

  @override
  Future<String?> read({required String key}) async => values[key];

  @override
  Future<void> write({required String key, required String value}) async {
    values[key] = value;
  }

  @override
  Future<void> delete({required String key}) async {
    values.remove(key);
  }
}
