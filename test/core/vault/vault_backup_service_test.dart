import 'dart:convert';
import 'dart:typed_data';

import 'package:dayfold/core/vault/vault_backup_service.dart';
import 'package:dayfold/core/vault/vault_recovery_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const String vaultId = 'backup_test_vault';
  const String passphrase = 'a sufficiently long backup recovery phrase';
  const String privateSentinel = 'DAYFOLD_BACKUP_PRIVATE_SENTINEL';

  late VaultRecoveryService recoveryService;
  late VaultBackupService backupService;
  late Uint8List masterKey;
  late Uint8List backupKey;
  late VaultRecoveryEnvelope recoveryEnvelope;
  late String backupJson;
  late Uint8List databaseBytes;

  setUp(() async {
    recoveryService = VaultRecoveryService();
    backupService = VaultBackupService(recoveryService: recoveryService);
    masterKey = await recoveryService.createVaultKey();
    recoveryEnvelope = await recoveryService.createRecoveryEnvelope(
      vaultId: vaultId,
      vaultKey: masterKey,
      recoveryPassphrase: passphrase,
    );
    backupKey = await recoveryService.derivePurposeKey(
      vaultKey: masterKey,
      vaultId: vaultId,
      purpose: 'backups',
    );
    databaseBytes = Uint8List.fromList(
      utf8.encode('Encrypted SQLite snapshot $privateSentinel'),
    );
    backupJson = await backupService.createBackup(
      recoveryEnvelope: recoveryEnvelope,
      backupKey: backupKey,
      databaseBytes: databaseBytes,
      createdAt: DateTime.utc(2026, 12, 31, 12),
    );
  });

  tearDown(() {
    masterKey.fillRange(0, masterKey.length, 0);
    backupKey.fillRange(0, backupKey.length, 0);
    databaseBytes.fillRange(0, databaseBytes.length, 0);
  });

  test('creates a portable backup without exposing its database payload', () {
    expect(backupJson, contains(VaultBackupService.formatName));
    expect(backupJson, contains(vaultId));
    expect(backupJson, isNot(contains(privateSentinel)));
    expect(backupJson, isNot(contains(passphrase)));
  });

  test('restores the original vault key and encrypted database bytes', () async {
    final RecoveredVaultBackup restored = await backupService.openBackup(
      backupJson: backupJson,
      recoveryPassphrase: passphrase,
    );

    expect(restored.recoveryEnvelope.vaultId, vaultId);
    expect(restored.createdAt, DateTime.utc(2026, 12, 31, 12));
    expect(restored.masterVaultKey, orderedEquals(masterKey));
    expect(restored.databaseBytes, orderedEquals(databaseBytes));
    restored.clear();
    expect(restored.masterVaultKey, everyElement(0));
    expect(restored.databaseBytes, everyElement(0));
  });

  test('rejects an incorrect recovery passphrase', () async {
    await expectLater(
      backupService.openBackup(
        backupJson: backupJson,
        recoveryPassphrase: 'a different recovery passphrase',
      ),
      throwsA(anything),
    );
  });

  test('rejects a modified encrypted database', () async {
    final Map<String, Object?> tampered = Map<String, Object?>.from(
      jsonDecode(backupJson) as Map,
    );
    final List<int> ciphertext = base64Url.decode(
      base64Url.normalize(tampered['cipherText']! as String),
    );
    ciphertext[0] ^= 0x01;
    tampered['cipherText'] = base64Url.encode(ciphertext).replaceAll('=', '');

    await expectLater(
      backupService.openBackup(
        backupJson: jsonEncode(tampered),
        recoveryPassphrase: passphrase,
      ),
      throwsFormatException,
    );
  });

  test('authenticates backup metadata as well as ciphertext', () async {
    final Map<String, Object?> tampered = Map<String, Object?>.from(
      jsonDecode(backupJson) as Map,
    )..['createdAt'] = '2026-12-30T12:00:00.000Z';

    await expectLater(
      backupService.openBackup(
        backupJson: jsonEncode(tampered),
        recoveryPassphrase: passphrase,
      ),
      throwsFormatException,
    );
  });

  test('rejects unsupported versions and oversized input before decryption', () async {
    final Map<String, Object?> unsupported = Map<String, Object?>.from(
      jsonDecode(backupJson) as Map,
    )..['formatVersion'] = 2;

    await expectLater(
      backupService.openBackup(
        backupJson: jsonEncode(unsupported),
        recoveryPassphrase: passphrase,
      ),
      throwsFormatException,
    );

    await expectLater(
      backupService.openBackup(
        backupJson: 'x' * (VaultBackupService.maximumBackupCharacters + 1),
        recoveryPassphrase: passphrase,
      ),
      throwsFormatException,
    );
  });
}
