import 'dart:io';

import 'package:dayfold/core/vault/device_vault_key_store.dart';
import 'package:dayfold/core/vault/local_vault_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const String recoveryPassphrase = 'a local vault test recovery phrase';

  late Directory supportDirectory;
  late _MemorySecureKeyValueStore secureStore;
  late LocalVaultController controller;

  setUp(() async {
    supportDirectory = await Directory.systemTemp.createTemp(
      'dayfold-local-vault-controller-',
    );
    secureStore = _MemorySecureKeyValueStore();
    controller = _createController(
      supportDirectory: supportDirectory,
      secureStore: secureStore,
    );
    await controller.initialize();
  });

  tearDown(() async {
    if (controller.status != LocalVaultStatus.needsSetup &&
        controller.status != LocalVaultStatus.initializing &&
        controller.status != LocalVaultStatus.error) {
      await controller.lock();
    }
    controller.dispose();
    if (await supportDirectory.exists()) {
      await supportDirectory.delete(recursive: true);
    }
  });

  test(
    'creates a vault, exports its recovery key and opens the journal',
    () async {
      expect(controller.status, LocalVaultStatus.needsSetup);

      await controller.createVault(recoveryPassphrase: recoveryPassphrase);
      expect(controller.status, LocalVaultStatus.needsRecoveryExport);
      expect(controller.activeVaultId, isNotNull);

      final File recoveryFile = File(
        '${supportDirectory.path}/Dayfold-Recovery-Test.json',
      );
      await controller.exportRecoveryEnvelope(
        destinationPath: recoveryFile.path,
      );

      expect(controller.status, LocalVaultStatus.ready);
      expect(await recoveryFile.exists(), isTrue);

      final String recoveryContents = await recoveryFile.readAsString();
      expect(recoveryContents, contains(controller.activeVaultId!));
      expect(recoveryContents, isNot(contains(recoveryPassphrase)));

      await controller.journalRepository.createEntry(
        title: 'First Dayfold entry',
        body: 'This is saved in the encrypted local journal.',
      );
    },
  );

  test(
    'reopens the same encrypted journal after lock and application restart',
    () async {
      await controller.createVault(recoveryPassphrase: recoveryPassphrase);
      await controller.exportRecoveryEnvelope(
        destinationPath: '${supportDirectory.path}/recovery.json',
      );
      await controller.journalRepository.createEntry(
        title: 'Survives restart',
        body: 'The local database is reopened after the vault is locked.',
      );
      await controller.lock();
      expect(controller.status, LocalVaultStatus.locked);

      controller.dispose();
      controller = _createController(
        supportDirectory: supportDirectory,
        secureStore: secureStore,
      );
      await controller.initialize();

      expect(controller.status, LocalVaultStatus.ready);
      final entries = await controller.journalRepository.listEntries();
      expect(entries, hasLength(1));
      expect(entries.single.title, 'Survives restart');
    },
  );

  test(
    'recovers the existing local database after the device key is lost',
    () async {
      await controller.createVault(recoveryPassphrase: recoveryPassphrase);
      final File recoveryFile = File(
        '${supportDirectory.path}/Dayfold-Recovery-Restore-Test.json',
      );
      await controller.exportRecoveryEnvelope(
        destinationPath: recoveryFile.path,
      );
      await controller.journalRepository.createEntry(
        title: 'Entry survives key recovery',
        body: 'The original encrypted database remains on this device.',
      );
      await controller.lock();

      final String recoveryEnvelope = await recoveryFile.readAsString();
      controller.dispose();
      secureStore = _MemorySecureKeyValueStore();
      controller = _createController(
        supportDirectory: supportDirectory,
        secureStore: secureStore,
      );
      await controller.initialize();
      expect(controller.status, LocalVaultStatus.locked);

      await controller.unlockWithRecoveryFile(
        envelopeJson: recoveryEnvelope,
        recoveryPassphrase: recoveryPassphrase,
      );

      expect(controller.status, LocalVaultStatus.ready);
      expect(controller.importedKeyWithoutLocalDatabase, isFalse);
      final entries = await controller.journalRepository.listEntries();
      expect(entries, hasLength(1));
      expect(entries.single.title, 'Entry survives key recovery');
    },
  );

  test('exports and restores a complete encrypted journal backup', () async {
    await controller.createVault(recoveryPassphrase: recoveryPassphrase);
    await controller.exportRecoveryEnvelope(
      destinationPath: '${supportDirectory.path}/recovery.json',
    );
    await controller.journalRepository.createEntry(
      title: 'Backup survives device loss',
      body: 'The full encrypted database is included in the backup.',
    );

    final File backupFile = File(
      '${supportDirectory.path}/Dayfold-Full-Backup.dayfold-backup',
    );
    await controller.exportEncryptedBackup(
      destinationPath: backupFile.path,
    );

    expect(controller.status, LocalVaultStatus.ready);
    expect(await backupFile.exists(), isTrue);
    final String backupJson = await backupFile.readAsString();
    expect(backupJson, contains('dayfold-encrypted-backup'));
    expect(backupJson, isNot(contains('Backup survives device loss')));

    await controller.lock();
    controller.dispose();

    final Directory cleanInstallDirectory = Directory(
      '${supportDirectory.path}/clean-install',
    );
    await cleanInstallDirectory.create(recursive: true);
    controller = _createController(
      supportDirectory: cleanInstallDirectory,
      secureStore: _MemorySecureKeyValueStore(),
    );
    await controller.initialize();

    expect(controller.status, LocalVaultStatus.needsSetup);
    await controller.restoreEncryptedBackup(
      backupJson: backupJson,
      recoveryPassphrase: recoveryPassphrase,
    );

    expect(controller.status, LocalVaultStatus.ready);
    final entries = await controller.journalRepository.listEntries();
    expect(entries, hasLength(1));
    expect(entries.single.title, 'Backup survives device loss');
    expect(
      entries.single.body,
      'The full encrypted database is included in the backup.',
    );
  });

  test('does not allow journal writes before recovery key export', () async {
    await controller.createVault(recoveryPassphrase: recoveryPassphrase);

    expect(controller.status, LocalVaultStatus.needsRecoveryExport);
    expect(() => controller.journalRepository, throwsStateError);
  });
}

LocalVaultController _createController({
  required Directory supportDirectory,
  required SecureKeyValueStore secureStore,
}) => LocalVaultController(
  supportDirectoryProvider: () async => supportDirectory,
  secureKeyValueStore: secureStore,
);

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
