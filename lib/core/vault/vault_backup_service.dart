import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'vault_recovery_service.dart';

/// A complete encrypted Dayfold journal backup.
///
/// The backup contains the already-encrypted SQLite database and the
/// passphrase-wrapped recovery envelope. It never contains a plaintext master
/// key or plaintext journal rows.
final class RecoveredVaultBackup {
  RecoveredVaultBackup({
    required this.recoveryEnvelope,
    required this.createdAt,
    required this.masterVaultKey,
    required this.databaseBytes,
  });

  final VaultRecoveryEnvelope recoveryEnvelope;
  final DateTime createdAt;

  /// Temporary key material owned by this result. Call [clear] after restore.
  final Uint8List masterVaultKey;

  /// The SQLite database remains encrypted with the vault's database key.
  final Uint8List databaseBytes;

  void clear() {
    masterVaultKey.fillRange(0, masterVaultKey.length, 0);
    databaseBytes.fillRange(0, databaseBytes.length, 0);
  }
}

/// Creates and opens the portable Dayfold backup format.
///
/// Format v1 encrypts a closed SQLite database snapshot with the vault's
/// purpose-specific `backups` key and authenticates the vault ID, format
/// version and creation time as associated data. The included recovery
/// envelope lets a clean installation recover the master key and derive the
/// backup key without any Dayfold account or server.
final class VaultBackupService {
  VaultBackupService({VaultRecoveryService? recoveryService, Xchacha20? cipher})
    : _recoveryService = recoveryService ?? VaultRecoveryService(),
      _cipher = cipher ?? Xchacha20.poly1305Aead();

  static const String formatName = 'dayfold-encrypted-backup';
  static const int formatVersion = 1;
  static const String cipherName = 'xchacha20-poly1305';

  /// Phase 1 has no attachments. Keep an explicit limit to bound memory usage
  /// while the authenticated-encryption API operates on in-memory buffers.
  static const int maximumDatabaseBytes = 128 * 1024 * 1024;
  static const int maximumBackupCharacters = 180 * 1024 * 1024;

  final VaultRecoveryService _recoveryService;
  final Xchacha20 _cipher;

  Future<String> createBackup({
    required VaultRecoveryEnvelope recoveryEnvelope,
    required List<int> backupKey,
    required List<int> databaseBytes,
    DateTime? createdAt,
  }) async {
    if (backupKey.length != VaultRecoveryEnvelope.keyLength ||
        backupKey.any((int value) => value < 0 || value > 255)) {
      throw ArgumentError.value(
        backupKey.length,
        'backupKey',
        'Expected a 32-byte purpose-derived backup key.',
      );
    }
    _validateDatabaseBytes(databaseBytes);

    final DateTime timestamp = (createdAt ?? DateTime.now()).toUtc();
    final String timestampText = timestamp.toIso8601String();
    final List<int> associatedData = _associatedData(
      vaultId: recoveryEnvelope.vaultId,
      createdAt: timestampText,
    );

    final SecretBox box = await _cipher.encrypt(
      databaseBytes,
      secretKey: SecretKey(backupKey),
      aad: associatedData,
    );

    final Map<String, Object?> envelope = <String, Object?>{
      'format': formatName,
      'formatVersion': formatVersion,
      'vaultId': recoveryEnvelope.vaultId,
      'createdAt': timestampText,
      'cipher': cipherName,
      'recoveryEnvelope': recoveryEnvelope.toJson(),
      'nonce': _encode(box.nonce),
      'cipherText': _encode(box.cipherText),
      'mac': _encode(box.mac.bytes),
    };

    final String serialized = jsonEncode(envelope);
    if (serialized.length > maximumBackupCharacters) {
      throw StateError(
        'The encrypted backup is too large for this Dayfold version.',
      );
    }
    return serialized;
  }

  /// Authenticates and decrypts a backup without installing or modifying it.
  ///
  /// The returned database bytes are still encrypted SQLite data. The master
  /// vault key is returned only for the caller to validate and install the
  /// restored database, then must be cleared with [RecoveredVaultBackup.clear].
  Future<RecoveredVaultBackup> openBackup({
    required String backupJson,
    required String recoveryPassphrase,
  }) async {
    if (backupJson.isEmpty || backupJson.length > maximumBackupCharacters) {
      throw const FormatException(
        'The selected Dayfold backup is too large or empty.',
      );
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(backupJson);
    } on FormatException {
      throw const FormatException(
        'The selected file is not a valid Dayfold backup.',
      );
    }
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException(
        'The selected file is not a valid Dayfold backup.',
      );
    }

    if (decoded['format'] != formatName ||
        decoded['formatVersion'] != formatVersion ||
        decoded['cipher'] != cipherName) {
      throw const FormatException('Unsupported Dayfold backup format.');
    }

    final Object? rawVaultId = decoded['vaultId'];
    if (rawVaultId is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(rawVaultId)) {
      throw const FormatException(
        'The Dayfold backup has an invalid vault ID.',
      );
    }

    final Object? rawCreatedAt = decoded['createdAt'];
    if (rawCreatedAt is! String) {
      throw const FormatException(
        'The Dayfold backup has no valid creation time.',
      );
    }
    final DateTime createdAt;
    try {
      createdAt = DateTime.parse(rawCreatedAt).toUtc();
    } on FormatException {
      throw const FormatException(
        'The Dayfold backup has an invalid creation time.',
      );
    }
    if (createdAt.toIso8601String() != rawCreatedAt) {
      throw const FormatException(
        'The Dayfold backup creation time is not canonical.',
      );
    }

    final Object? rawRecoveryEnvelope = decoded['recoveryEnvelope'];
    if (rawRecoveryEnvelope is! Map<String, dynamic>) {
      throw const FormatException(
        'The Dayfold backup is missing its recovery envelope.',
      );
    }
    final VaultRecoveryEnvelope recoveryEnvelope =
        VaultRecoveryEnvelope.fromJson(
          Map<String, Object?>.from(rawRecoveryEnvelope),
        );
    if (recoveryEnvelope.vaultId != rawVaultId) {
      throw const FormatException(
        'The backup and recovery envelope belong to different vaults.',
      );
    }

    final List<int> nonce = _decode(
      decoded['nonce'],
      field: 'nonce',
      expectedLength: VaultRecoveryEnvelope.nonceLength,
    );
    final List<int> cipherText = _decode(
      decoded['cipherText'],
      field: 'encrypted database',
      expectedLength: null,
    );
    if (cipherText.isEmpty || cipherText.length > maximumDatabaseBytes) {
      throw const FormatException('The backup database size is invalid.');
    }
    final List<int> mac = _decode(
      decoded['mac'],
      field: 'authentication tag',
      expectedLength: VaultRecoveryEnvelope.macLength,
    );

    final Uint8List masterKey = await _recoveryService.recoverVaultKey(
      envelope: recoveryEnvelope,
      recoveryPassphrase: recoveryPassphrase,
    );
    Uint8List? backupKey;

    try {
      backupKey = await _recoveryService.derivePurposeKey(
        vaultKey: masterKey,
        vaultId: recoveryEnvelope.vaultId,
        purpose: 'backups',
      );

      final List<int> clearDatabase;
      try {
        clearDatabase = await _cipher.decrypt(
          SecretBox(cipherText, nonce: nonce, mac: Mac(mac)),
          secretKey: SecretKey(backupKey),
          aad: _associatedData(vaultId: rawVaultId, createdAt: rawCreatedAt),
        );
      } catch (_) {
        throw const FormatException(
          'The backup could not be authenticated. Check the file and recovery passphrase.',
        );
      }

      _validateDatabaseBytes(clearDatabase);
      return RecoveredVaultBackup(
        recoveryEnvelope: recoveryEnvelope,
        createdAt: createdAt,
        masterVaultKey: masterKey,
        databaseBytes: Uint8List.fromList(clearDatabase),
      );
    } catch (_) {
      masterKey.fillRange(0, masterKey.length, 0);
      rethrow;
    } finally {
      backupKey?.fillRange(0, backupKey.length, 0);
    }
  }

  static List<int> _associatedData({
    required String vaultId,
    required String createdAt,
  }) => utf8.encode('dayfold:encrypted-backup:v1:$vaultId:$createdAt');

  static String _encode(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');

  static List<int> _decode(
    Object? raw, {
    required String field,
    required int? expectedLength,
  }) {
    if (raw is! String || !RegExp(r'^[A-Za-z0-9_-]*$').hasMatch(raw)) {
      throw FormatException('The Dayfold backup $field is malformed.');
    }

    try {
      final List<int> bytes = base64Url.decode(base64Url.normalize(raw));
      if ((expectedLength != null && bytes.length != expectedLength) ||
          _encode(bytes) != raw) {
        throw FormatException(
          'The Dayfold backup $field has an invalid length.',
        );
      }
      return bytes;
    } on FormatException {
      rethrow;
    } catch (_) {
      throw FormatException('The Dayfold backup $field is malformed.');
    }
  }

  static void _validateDatabaseBytes(List<int> bytes) {
    if (bytes.isEmpty || bytes.length > maximumDatabaseBytes) {
      throw ArgumentError.value(
        bytes.length,
        'databaseBytes',
        'The encrypted database must be between 1 byte and 128 MiB.',
      );
    }
  }
}
