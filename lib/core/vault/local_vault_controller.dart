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
