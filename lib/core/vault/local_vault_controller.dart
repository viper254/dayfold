import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../database/dayfold_database.dart';
import '../journal/encrypted_journal_repository.dart';
import '../vault/device_vault_key_store.dart';
import '../vault/vault_backup_service.dart';
import '../vault/vault_database_session.dart';
import '../vault/vault_recovery_service.dart';
import '../vault/vault_session_manager.dart';

enum LocalVaultStatus {
  initializing,
  needsSetup,
  needsRecoveryExport,
  locked,
  ready,
  maintenance,
  error,
}

/// Owns the local vault lifecycle and the first offline journal repository.
///
/// The only persistent journal database is in the operating-system application
/// support directory. Device keys remain in OS secure storage. The portable
/// recovery envelope contains a wrapped vault key, not journal entries.
final class LocalVaultController extends ChangeNotifier {
  LocalVaultController({
    required this._supportDirectoryProvider,
    required this._secureKeyValueStore,
    VaultRecoveryService? recoveryService,
    VaultBackupService? backupService,
  }) : _recoveryService = recoveryService ?? VaultRecoveryService(),
       _backupService = backupService ?? VaultBackupService();

  factory LocalVaultController.production() {
    return LocalVaultController(
      supportDirectoryProvider: getApplicationSupportDirectory,
      secureKeyValueStore: FlutterSecureKeyValueStore(),
    );
  }

  final Future<Directory> Function() _supportDirectoryProvider;
  final SecureKeyValueStore _secureKeyValueStore;
  final VaultRecoveryService _recoveryService;
  final VaultBackupService _backupService;

  LocalVaultStatus _status = LocalVaultStatus.initializing;
  LocalVaultStatus get status => _status;

  String? _errorMessage;
  String? get errorMessage => _errorMessage;

  String _initializationStep = 'Starting Dayfold';
  String get initializationStep => _initializationStep;

  String? _recoveryFilePath;
  String? get recoveryFilePath => _recoveryFilePath;

  String? _lastBackupPath;
  String? get lastBackupPath => _lastBackupPath;

  bool _importedKeyWithoutLocalDatabase = false;
  bool get importedKeyWithoutLocalDatabase => _importedKeyWithoutLocalDatabase;

  Directory? _applicationDirectory;
  File? _profileFile;
  File? _databaseFile;
  _LocalVaultProfile? _profile;
  VaultSessionManager? _vaultSession;
  VaultDatabaseSession? _databaseSession;
  EncryptedJournalRepository? _journalRepository;

  bool get isReady => _status == LocalVaultStatus.ready;
  String? get activeVaultId => _profile?.vaultId;

  EncryptedJournalRepository get journalRepository {
    final EncryptedJournalRepository? repository = _journalRepository;
    if (!isReady || repository == null) {
      throw StateError('Unlock the local vault before using the journal.');
    }
    return repository;
  }

  Future<void> initialize() async {
    _errorMessage = null;
    _setStatus(LocalVaultStatus.initializing);
    _setInitializationStep('Finding Dayfold storage');
    try {
      // A missing or unresponsive platform-channel reply must not leave the
      // application on an endless loading screen.
      final Directory supportDirectory = await _supportDirectoryProvider()
          .timeout(
            const Duration(seconds: 15),
            onTimeout: () => throw TimeoutException(
              'The operating system did not return the application storage directory. '
              'Dayfold could not continue startup.',
            ),
          );
      _setInitializationStep('Preparing the local vault folder');
      _applicationDirectory = Directory(
        '${supportDirectory.path}${Platform.pathSeparator}Dayfold',
      );
      await _applicationDirectory!.create(recursive: true);

      _profileFile = File(
        '${_applicationDirectory!.path}${Platform.pathSeparator}vault-profile.json',
      );
      _databaseFile = File(
        '${_applicationDirectory!.path}${Platform.pathSeparator}journal.db',
      );
      _createSessionServices();

      _setInitializationStep('Checking for an existing vault');
      if (!await _profileFile!.exists()) {
        _profile = null;
        _setInitializationStep('Ready for first-time setup');
        _setStatus(LocalVaultStatus.needsSetup);
        return;
      }

      _setInitializationStep('Reading the local vault profile');
      _profile = _LocalVaultProfile.fromJson(
        jsonDecode(await _profileFile!.readAsString()),
      );

      _setInitializationStep('Unlocking this device and opening the journal');
      final bool unlocked = await _databaseSession!.unlockWithDeviceKey(
        vaultId: _profile!.vaultId,
      );
      if (!unlocked) {
        _setInitializationStep('Vault needs recovery');
        _setStatus(LocalVaultStatus.locked);
        return;
      }

      if (!_profile!.recoveryExported) {
        _setStatus(LocalVaultStatus.needsRecoveryExport);
        return;
      }

      _setInitializationStep('Preparing your journal');
      _openRepository();
      _setInitializationStep('Ready');
      _setStatus(LocalVaultStatus.ready);
    } catch (error) {
      _setInitializationStep('Startup stopped');
      _errorMessage = _friendlyError(error);
      _setStatus(LocalVaultStatus.error);
    }
  }

  Future<void> createVault({required String recoveryPassphrase}) async {
    if (_status != LocalVaultStatus.needsSetup) {
      throw StateError('A local vault already exists or is being opened.');
    }
    _ensureSessionServices();

    final String vaultId = _newVaultId();
    final VaultRecoveryEnvelope envelope = await _vaultSession!.createVault(
      vaultId: vaultId,
      recoveryPassphrase: recoveryPassphrase,
    );

    _profile = _LocalVaultProfile(
      vaultId: vaultId,
      envelope: envelope,
      recoveryExported: false,
    );
    await _writeProfile();
    _recoveryFilePath = null;
    _setStatus(LocalVaultStatus.needsRecoveryExport);
  }

  /// Saves the portable key envelope to a user-selected file, then opens the
  /// encrypted database. The file does not contain journal entries or a backup.
  Future<void> exportRecoveryEnvelope({required String destinationPath}) async {
    if (_profile == null || _vaultSession?.isUnlocked != true) {
      throw StateError('Create or unlock a vault before exporting its key.');
    }
    if (destinationPath.trim().isEmpty) {
      throw ArgumentError.value(destinationPath, 'destinationPath');
    }

    final File destination = File(destinationPath);
    await destination.parent.create(recursive: true);
    await destination.writeAsString(
      const JsonEncoder.withIndent('  ').convert(_profile!.envelope.toJson()),
      flush: true,
    );

    _profile = _profile!.copyWith(recoveryExported: true);
    await _writeProfile();
    _recoveryFilePath = destination.path;

    if (!_databaseSession!.isOpen) {
      await _databaseSession!.openForActiveVault();
    }
    _openRepository();
    _setStatus(LocalVaultStatus.ready);
  }

  /// Writes one portable, authenticated, encrypted snapshot of this vault.
  ///
  /// The encrypted database is checkpointed and closed before its bytes are
  /// copied. The database is then reopened on this device even when export
  /// fails, so backing up never intentionally leaves the journal locked.
  Future<void> exportEncryptedBackup({
    required String destinationPath,
  }) async {
    if (_status != LocalVaultStatus.ready ||
        _profile == null ||
        _vaultSession?.isUnlocked != true ||
        _databaseSession?.isOpen != true) {
      throw StateError('Unlock the journal before creating a backup.');
    }
    if (destinationPath.trim().isEmpty) {
      throw ArgumentError.value(destinationPath, 'destinationPath');
    }

    final File destination = File(destinationPath).absolute;
    if (destination.path == _databaseFile!.absolute.path ||
        destination.path == _profileFile!.absolute.path) {
      throw ArgumentError.value(
        destinationPath,
        'destinationPath',
        'Choose a separate file for the encrypted backup.',
      );
    }

    final String vaultId = _profile!.vaultId;
    final VaultRecoveryEnvelope recoveryEnvelope = _profile!.envelope;
    final Uint8List backupKey = await _vaultSession!.derivePurposeKey(
      purpose: 'backups',
    );
    _setInitializationStep('Preparing an encrypted journal snapshot');
    _setStatus(LocalVaultStatus.maintenance);

    try {
      final checkpoint = await _databaseSession!.database
          .customSelect('PRAGMA wal_checkpoint(TRUNCATE)')
          .getSingle();
      if (checkpoint.data.isEmpty || checkpoint.data.values.first != 0) {
        throw StateError(
          'Dayfold could not safely checkpoint the journal database. '
          'Close other journal activity and try again.',
        );
      }

      // Close the database before reading the main file so a committed write
      // cannot be left only in a WAL sidecar.
      await _databaseSession!.lock();

      final File walFile = File('${_databaseFile!.path}-wal');
      if (await walFile.exists() && await walFile.length() > 0) {
        throw StateError(
          'The journal database still has pending SQLite WAL data. '
          'Dayfold did not create an incomplete backup.',
        );
      }

      final int databaseLength = await _databaseFile!.length();
      if (databaseLength == 0 ||
          databaseLength > VaultBackupService.maximumDatabaseBytes) {
        throw StateError(
          'The local database is empty or exceeds this version’s '
          '128 MiB backup limit.',
        );
      }

      final Uint8List databaseBytes = await _databaseFile!.readAsBytes();
      try {
        final String backupContents = await _backupService.createBackup(
          recoveryEnvelope: recoveryEnvelope,
          backupKey: backupKey,
          databaseBytes: databaseBytes,
        );
        _setInitializationStep('Writing the encrypted backup file');
        await _writeBackupFileAtomically(destination, backupContents);
        _lastBackupPath = destination.path;
      } finally {
        databaseBytes.fillRange(0, databaseBytes.length, 0);
      }
    } finally {
      backupKey.fillRange(0, backupKey.length, 0);

      // Restore the in-memory session and database after success or failure.
      try {
        if (!_databaseSession!.isOpen) {
          final bool unlocked = await _databaseSession!.unlockWithDeviceKey(
            vaultId: vaultId,
          );
          if (!unlocked) {
            throw StateError('The device vault key disappeared during backup.');
          }
          _openRepository();
        }
        if (_status == LocalVaultStatus.maintenance) {
          _setInitializationStep('Backup complete');
          _setStatus(LocalVaultStatus.ready);
        }
      } catch (error) {
        _journalRepository = null;
        _errorMessage = _friendlyError(error);
        _setStatus(LocalVaultStatus.error);
        rethrow;
      }
    }
  }

  /// Restores a complete backup only into a clean installation.
  ///
  /// The database is first decrypted from the backup container into a staged
  /// file, then opened with the derived database key and checked with SQLite's
  /// integrity checker. Only after validation is it installed. Existing vault
  /// profiles or non-empty databases are never overwritten.
  Future<void> restoreEncryptedBackup({
    required String backupJson,
    required String recoveryPassphrase,
  }) async {
    if (_status != LocalVaultStatus.needsSetup || _profile != null) {
      throw StateError(
        'A backup can only be restored into a clean Dayfold installation. '
        'The existing vault will not be replaced.',
      );
    }
    _ensureSessionServices();
    final File? databaseFile = _databaseFile;
    final File? profileFile = _profileFile;
    if (databaseFile == null || profileFile == null) {
      throw StateError('Local vault storage has not been initialized.');
    }
    if (await profileFile.exists()) {
      throw StateError('A local vault profile already exists.');
    }
    if (await databaseFile.exists()) {
      if (await databaseFile.length() > 0) {
        throw StateError(
          'A local journal database already exists. Dayfold will not overwrite it.',
        );
      }
      await databaseFile.delete();
    }

    final File stagedFile = File('${databaseFile.path}.restore.tmp');
    final File stagedWal = File('${stagedFile.path}-wal');
    final File stagedShm = File('${stagedFile.path}-shm');
    final DeviceVaultKeyStore deviceKeyStore = DeviceVaultKeyStore(
      keyValueStore: _secureKeyValueStore,
    );

    // Remove only abandoned staging artifacts from an earlier interrupted
    // restore. A non-empty canonical sidecar means this is not a clean target.
    for (final File sidecar in <File>[
      File('${databaseFile.path}-wal'),
      File('${databaseFile.path}-shm'),
    ]) {
      if (await sidecar.exists()) {
        if (await sidecar.length() > 0) {
          throw StateError(
            'Unrecognised journal database sidecar data exists. '
            'Dayfold will not overwrite it during restore.',
          );
        }
        await sidecar.delete();
      }
    }
    for (final File temporary in <File>[stagedFile, stagedWal, stagedShm]) {
      if (await temporary.exists()) {
        await temporary.delete();
      }
    }

    RecoveredVaultBackup? backup;
    bool databaseInstalled = false;
    bool deviceKeyWriteAttempted = false;
    _setInitializationStep('Authenticating the encrypted backup');
    _setStatus(LocalVaultStatus.maintenance);

    try {
      backup = await _backupService.openBackup(
        backupJson: backupJson,
        recoveryPassphrase: recoveryPassphrase,
      );
      final String vaultId = backup.recoveryEnvelope.vaultId;

      _setInitializationStep('Validating the encrypted journal database');
      final Uint8List databaseKeyBytes = await _recoveryService.derivePurposeKey(
        vaultKey: backup.masterVaultKey,
        vaultId: vaultId,
        purpose: 'database',
      );

      try {
        await stagedFile.writeAsBytes(backup.databaseBytes, flush: true);
        final String databaseKey = base64Url
            .encode(databaseKeyBytes)
            .replaceAll('=', '');
        final DayfoldDatabase stagedDatabase = DayfoldDatabase(
          file: stagedFile,
          databaseKey: databaseKey,
        );
        try {
          await stagedDatabase.customSelect('SELECT COUNT(*) FROM sqlite_master')
              .getSingle();
          final integrity = await stagedDatabase
              .customSelect('PRAGMA integrity_check')
              .getSingle();
          if (integrity.data.isEmpty ||
              integrity.data.values.first != 'ok') {
            throw const FormatException(
              'The encrypted journal database failed SQLite integrity checks.',
            );
          }
          final table = await stagedDatabase
              .customSelect(
                "SELECT COUNT(*) FROM sqlite_master "
                "WHERE type = 'table' AND name = 'journal_entries'",
              )
              .getSingle();
          if (table.data.isEmpty || table.data.values.first != 1) {
            throw const FormatException(
              'The backup does not contain a Dayfold journal database.',
            );
          }
          await stagedDatabase
              .customSelect('SELECT COUNT(*) FROM journal_entries')
              .getSingle();
        } finally {
          await stagedDatabase.close();
        }
      } finally {
        databaseKeyBytes.fillRange(0, databaseKeyBytes.length, 0);
      }

      // Install the verified database and profile only after the staged copy
      // has opened with the expected cipher and passed integrity validation.
      await stagedFile.rename(databaseFile.path);
      databaseInstalled = true;
      _profile = _LocalVaultProfile(
        vaultId: vaultId,
        envelope: backup.recoveryEnvelope,
        recoveryExported: true,
      );
      await _writeProfile();

      final Uint8List? existingDeviceKey = await deviceKeyStore.readMasterKey(
        vaultId: vaultId,
      );
      if (existingDeviceKey != null) {
        existingDeviceKey.fillRange(0, existingDeviceKey.length, 0);
        throw StateError(
          'A device key already exists for this vault ID. '
          'Dayfold will not replace existing key material.',
        );
      }

      deviceKeyWriteAttempted = true;
      await deviceKeyStore.writeMasterKey(
        vaultId: vaultId,
        masterKey: backup.masterVaultKey,
      );
      final bool opened = await _databaseSession!.unlockWithDeviceKey(
        vaultId: vaultId,
      );
      if (!opened) {
        throw StateError('Dayfold could not open the restored vault.');
      }

      _openRepository();
      // Authenticate every journal row before reporting restore success.
      await _journalRepository!.listEntries();
      _importedKeyWithoutLocalDatabase = false;
      _recoveryFilePath = null;
      _lastBackupPath = null;
      _setInitializationStep('Backup restored');
      _setStatus(LocalVaultStatus.ready);
    } catch (_) {
      if (_databaseSession?.isOpen == true) {
        try {
          await _databaseSession!.lock();
        } catch (_) {
          // Continue rollback even if closing the staged/restored database fails.
        }
      } else if (_vaultSession?.isUnlocked == true) {
        _vaultSession!.lock();
      }

      if (deviceKeyWriteAttempted && _profile != null) {
        try {
          await deviceKeyStore.deleteMasterKey(vaultId: _profile!.vaultId);
        } catch (_) {
          // Preserve the original restore error.
        }
      }
      if (await profileFile.exists()) {
        try {
          await profileFile.delete();
        } catch (_) {
          // Preserve the original restore error.
        }
      }
      final File pendingProfile = File('${profileFile.path}.tmp');
      if (await pendingProfile.exists()) {
        try {
          await pendingProfile.delete();
        } catch (_) {
          // Preserve the original restore error.
        }
      }
      if (databaseInstalled && await databaseFile.exists()) {
        try {
          await databaseFile.delete();
        } catch (_) {
          // Preserve the original restore error.
        }
      }
      for (final File sidecar in <File>[
        File('${databaseFile.path}-wal'),
        File('${databaseFile.path}-shm'),
      ]) {
        if (await sidecar.exists()) {
          try {
            await sidecar.delete();
          } catch (_) {
            // Preserve the original restore error.
          }
        }
      }
      _profile = null;
      _journalRepository = null;
      _setInitializationStep('Restore stopped; existing data was not replaced');
      _setStatus(LocalVaultStatus.needsSetup);
      rethrow;
    } finally {
      backup?.clear();
      for (final File temporary in <File>[stagedFile, stagedWal, stagedShm]) {
        if (await temporary.exists()) {
          try {
            await temporary.delete();
          } catch (_) {}
        }
      }
    }
  }

  Future<void> _writeBackupFileAtomically(
    File destination,
    String contents,
  ) async {
    await destination.parent.create(recursive: true);
    final File temporary = File('${destination.path}.tmp');
    final File previous = File('${destination.path}.previous');

    // Recover an earlier backup if the process stopped between moving the
    // original destination aside and installing the temporary replacement.
    if (!await destination.exists() && await previous.exists()) {
      await previous.rename(destination.path);
    }
    await temporary.writeAsString(contents, flush: true);

    bool previousMoved = false;
    try {
      if (await destination.exists()) {
        if (await previous.exists()) {
          await previous.delete();
        }
        await destination.rename(previous.path);
        previousMoved = true;
      }
      await temporary.rename(destination.path);
      if (previousMoved && await previous.exists()) {
        try {
          await previous.delete();
        } catch (_) {
          // The new destination is valid; retain the previous copy for safety.
        }
      }
    } catch (_) {
      if (await temporary.exists()) {
        try {
          await temporary.delete();
        } catch (_) {
          // Preserve the original file-operation failure.
        }
      }
      if (previousMoved &&
          !await destination.exists() &&
          await previous.exists()) {
        await previous.rename(destination.path);
      }
      rethrow;
    }
  }

  Future<void> unlockWithDeviceKey() async {
    if (_status != LocalVaultStatus.locked) {
      throw StateError('The local vault is not waiting for device unlock.');
    }
    _ensureSessionServices();

    final bool unlocked = await _databaseSession!.unlockWithDeviceKey(
      vaultId: _profile!.vaultId,
    );
    if (!unlocked) {
      throw StateError(
        'No device key was found. Use the recovery file to unlock this vault.',
      );
    }
    if (!_profile!.recoveryExported) {
      _setStatus(LocalVaultStatus.needsRecoveryExport);
      return;
    }
    _openRepository();
    _setStatus(LocalVaultStatus.ready);
  }

  /// Recovers the key from a file selected by the user.
  ///
  /// A recovery envelope is not a database backup. If this installation does
  /// not already have the encrypted journal database, the result will be an
  /// empty journal until a separate data backup/restore feature exists.
  Future<void> unlockWithRecoveryFile({
    required String envelopeJson,
    required String recoveryPassphrase,
  }) async {
    _ensureSessionServices();

    final Object? decoded = jsonDecode(envelopeJson);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException(
        'The selected file is not a Dayfold recovery file.',
      );
    }
    final VaultRecoveryEnvelope envelope = VaultRecoveryEnvelope.fromJson(
      Map<String, Object?>.from(decoded),
    );

    if (_profile != null && _profile!.vaultId != envelope.vaultId) {
      throw StateError(
        'This recovery file belongs to a different vault. Dayfold will not '
        'replace the vault already registered on this installation.',
      );
    }
    if (_profile != null &&
        jsonEncode(_profile!.envelope.toJson()) !=
            jsonEncode(envelope.toJson())) {
      throw StateError(
        'The recovery file does not match this installation’s saved vault '
        'profile. The existing device key will not be replaced.',
      );
    }

    final bool databaseExisted = await _databaseFile!.exists();
    if (_databaseSession!.isOpen) {
      await _databaseSession!.lock();
    } else if (_vaultSession!.isUnlocked) {
      _vaultSession!.lock();
    }

    await _databaseSession!.unlockWithRecovery(
      envelope: envelope,
      recoveryPassphrase: recoveryPassphrase,
    );

    _importedKeyWithoutLocalDatabase = !databaseExisted;
    _profile = _LocalVaultProfile(
      vaultId: envelope.vaultId,
      envelope: envelope,
      recoveryExported: true,
    );
    await _writeProfile();
    _openRepository();
    _setStatus(LocalVaultStatus.ready);
  }

  Future<void> lock() async {
    _ensureSessionServices();
    try {
      if (_databaseSession!.isOpen) {
        await _databaseSession!.lock();
      } else if (_vaultSession!.isUnlocked) {
        _vaultSession!.lock();
      }
    } finally {
      _journalRepository = null;
      _setStatus(LocalVaultStatus.locked);
    }
  }

  void clearError() {
    _errorMessage = null;
    if (_profile == null) {
      _setStatus(LocalVaultStatus.needsSetup);
    } else {
      _setStatus(LocalVaultStatus.locked);
    }
  }

  void _createSessionServices() {
    _vaultSession = VaultSessionManager(
      recoveryService: _recoveryService,
      deviceKeyStore: DeviceVaultKeyStore(keyValueStore: _secureKeyValueStore),
    );
    _databaseSession = VaultDatabaseSession(
      databaseFile: _databaseFile!,
      vaultSession: _vaultSession!,
    );
  }

  void _ensureSessionServices() {
    if (_vaultSession == null || _databaseSession == null) {
      if (_databaseFile == null) {
        throw StateError('Local vault storage has not been initialized.');
      }
      _createSessionServices();
    }
  }

  void _openRepository() {
    _journalRepository = EncryptedJournalRepository(
      databaseSession: _databaseSession!,
      vaultSession: _vaultSession!,
    );
  }

  Future<void> _writeProfile() async {
    final File? profileFile = _profileFile;
    final _LocalVaultProfile? profile = _profile;
    if (profileFile == null || profile == null) {
      throw StateError('There is no local vault profile to save.');
    }

    final File pending = File('${profileFile.path}.tmp');
    await pending.writeAsString(
      const JsonEncoder.withIndent('  ').convert(profile.toJson()),
      flush: true,
    );
    if (await profileFile.exists()) {
      await profileFile.delete();
    }
    await pending.rename(profileFile.path);
  }

  void _setInitializationStep(String step) {
    _initializationStep = step;
    notifyListeners();
  }

  void _setStatus(LocalVaultStatus status) {
    _status = status;
    notifyListeners();
  }

  static String _newVaultId() {
    final math.Random random = math.Random.secure();
    final List<int> bytes = List<int>.generate(
      18,
      (_) => random.nextInt(256),
      growable: false,
    );
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  static String _friendlyError(Object error) {
    final String detail = error.toString();
    if (detail.contains('Secret Service') ||
        detail.contains('org.freedesktop.secrets') ||
        detail.contains('keyring')) {
      return 'Dayfold cannot reach your Linux keyring. Unlock your desktop keyring '
          'and make sure a Secret Service provider is running, then restart Dayfold. '
          'For safety, Dayfold will not store vault keys in a plain file.';
    }
    return detail.replaceFirst('Exception: ', '');
  }
}

final class _LocalVaultProfile {
  const _LocalVaultProfile({
    required this.vaultId,
    required this.envelope,
    required this.recoveryExported,
  });

  final String vaultId;
  final VaultRecoveryEnvelope envelope;
  final bool recoveryExported;

  _LocalVaultProfile copyWith({bool? recoveryExported}) {
    return _LocalVaultProfile(
      vaultId: vaultId,
      envelope: envelope,
      recoveryExported: recoveryExported ?? this.recoveryExported,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'profileVersion': 1,
    'vaultId': vaultId,
    'recoveryExported': recoveryExported,
    'recoveryEnvelope': envelope.toJson(),
  };

  factory _LocalVaultProfile.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value['profileVersion'] != 1 ||
        value['vaultId'] is! String ||
        value['recoveryExported'] is! bool ||
        value['recoveryEnvelope'] is! Map<String, dynamic>) {
      throw const FormatException(
        'The local Dayfold vault profile is invalid.',
      );
    }

    final VaultRecoveryEnvelope envelope = VaultRecoveryEnvelope.fromJson(
      Map<String, Object?>.from(value['recoveryEnvelope'] as Map),
    );
    final String vaultId = value['vaultId'] as String;
    if (vaultId != envelope.vaultId) {
      throw const FormatException(
        'The local vault profile does not match its recovery key.',
      );
    }

    return _LocalVaultProfile(
      vaultId: vaultId,
      envelope: envelope,
      recoveryExported: value['recoveryExported'] as bool,
    );
  }
}
