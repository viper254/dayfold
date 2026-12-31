import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/vault/local_vault_controller.dart';
import '../../../core/vault/vault_backup_service.dart';
import '../../journal/presentation/journal_home_screen.dart';

class TodayScreen extends StatelessWidget {
  const TodayScreen({super.key, required this.controller});

  final LocalVaultController controller;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (BuildContext context, Widget? child) {
        return switch (controller.status) {
          LocalVaultStatus.initializing => _LoadingScreen(
            step: controller.initializationStep,
          ),
          LocalVaultStatus.needsSetup => _CreateVaultScreen(
            controller: controller,
          ),
          LocalVaultStatus.needsRecoveryExport => _RecoveryExportScreen(
            controller: controller,
          ),
          LocalVaultStatus.locked => _UnlockScreen(controller: controller),
          LocalVaultStatus.maintenance => _LoadingScreen(
            step: controller.initializationStep,
          ),
          LocalVaultStatus.ready => JournalHomeScreen(controller: controller),
          LocalVaultStatus.error => _ErrorScreen(controller: controller),
        };
      },
    );
  }
}

class _LoadingScreen extends StatelessWidget {
  const _LoadingScreen({required this.step});

  final String step;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const CircularProgressIndicator(),
            const SizedBox(height: 18),
            Text(
              'Opening your private journal…',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              step,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CreateVaultScreen extends StatefulWidget {
  const _CreateVaultScreen({required this.controller});

  final LocalVaultController controller;

  @override
  State<_CreateVaultScreen> createState() => _CreateVaultScreenState();
}

class _CreateVaultScreenState extends State<_CreateVaultScreen> {
  final TextEditingController _passphrase = TextEditingController();
  final TextEditingController _confirmation = TextEditingController();
  bool _working = false;

  @override
  void dispose() {
    _passphrase.dispose();
    _confirmation.dispose();
    super.dispose();
  }

  Future<void> _createVault() async {
    if (_passphrase.text.runes.length < 12) {
      _showMessage('Use a recovery passphrase of at least 12 characters.');
      return;
    }
    if (_passphrase.text != _confirmation.text) {
      _showMessage('The recovery passphrases do not match.');
      return;
    }

    setState(() => _working = true);
    try {
      final String recoveryPhrase = _passphrase.text;
      _passphrase.clear();
      _confirmation.clear();
      await widget.controller.createVault(recoveryPassphrase: recoveryPhrase);
      if (!mounted) return;
      await _saveRecoveryFile(context, widget.controller);
    } catch (error) {
      if (mounted) _showMessage(error.toString());
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _restoreBackup() async {
    if (_working) return;
    setState(() => _working = true);
    try {
      const XTypeGroup typeGroup = XTypeGroup(
        label: 'Dayfold encrypted backup',
        extensions: <String>['dayfold-backup'],
      );
      final XFile? file = await openFile(
        acceptedTypeGroups: <XTypeGroup>[typeGroup],
      );
      if (file == null) return;

      final int fileLength = await file.length();
      if (fileLength > VaultBackupService.maximumBackupCharacters) {
        throw StateError('The selected backup is too large for this version of Dayfold.');
      }

      if (!mounted) return;

      final TextEditingController recoveryPassphrase =
          TextEditingController();
      final String? phrase;
      try {
        phrase = await showDialog<String>(
          context: context,
          builder: (BuildContext dialogContext) => AlertDialog(
            title: const Text('Restore your journal'),
            content: TextField(
              controller: recoveryPassphrase,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: 'Recovery passphrase',
              ),
              onSubmitted: (_) => Navigator.of(
                dialogContext,
              ).pop(recoveryPassphrase.text),
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(
                  dialogContext,
                ).pop(recoveryPassphrase.text),
                child: const Text('Restore'),
              ),
            ],
          ),
        );
      } finally {
        recoveryPassphrase.dispose();
      }
      if (phrase == null) return;

      await widget.controller.restoreEncryptedBackup(
        backupJson: await file.readAsString(),
        recoveryPassphrase: phrase,
      );
    } catch (error) {
      if (mounted) _showMessage(error.toString());
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(32),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const _BrandMark(),
                  const SizedBox(height: 52),
                  Text(
                    'A space that is yours.',
                    style: theme.textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.8,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Create your local vault to begin writing. Your journal '
                    'stays on this device and works without an account.',
                    style: theme.textTheme.bodyLarge?.copyWith(height: 1.5),
                  ),
                  const SizedBox(height: 32),
                  Text(
                    'Create a recovery passphrase',
                    style: theme.textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _passphrase,
                    obscureText: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      labelText: 'Recovery passphrase',
                      helperText: 'At least 12 characters. You will need it to recover your vault key.',
                    ),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _confirmation,
                    obscureText: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      labelText: 'Confirm recovery passphrase',
                    ),
                    onSubmitted: (_) => _working ? null : _createVault(),
                  ),
                  const SizedBox(height: 24),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _working ? null : _createVault,
                      icon: _working
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.lock_open_rounded),
                      label: Text(
                        _working ? 'Creating vault…' : 'Create my vault',
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  TextButton.icon(
                    onPressed: _working ? null : _restoreBackup,
                    icon: const Icon(Icons.restore_rounded),
                    label: const Text('Restore from encrypted backup'),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Restoring requires the backup’s recovery passphrase. '
                    'Dayfold will not overwrite an existing vault.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'Keep this passphrase safe. Dayfold does not know it and '
                    'cannot reset it for you.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RecoveryExportScreen extends StatefulWidget {
  const _RecoveryExportScreen({required this.controller});

  final LocalVaultController controller;

  @override
  State<_RecoveryExportScreen> createState() => _RecoveryExportScreenState();
}

class _RecoveryExportScreenState extends State<_RecoveryExportScreen> {
  bool _working = false;

  Future<void> _export() async {
    setState(() => _working = true);
    try {
      await _saveRecoveryFile(context, widget.controller);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(error.toString())));
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const _BrandMark(),
                  const SizedBox(height: 44),
                  Icon(
                    Icons.key_rounded,
                    size: 42,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'Save your recovery key',
                    style: theme.textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Save the recovery file somewhere separate from this '
                    'device. It contains the encrypted key material needed '
                    'to recover your vault.',
                    style: theme.textTheme.bodyLarge?.copyWith(height: 1.5),
                  ),
                  const SizedBox(height: 18),
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.tertiaryContainer,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Text(
                      'Important: this file is a recovery key, not a backup '
                      'of your journal entries. Encrypted journal backup and '
                      'cross-device sync are not implemented yet.',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onTertiaryContainer,
                        height: 1.45,
                      ),
                    ),
                  ),
                  const SizedBox(height: 24),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _working ? null : _export,
                      icon: _working
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.save_alt_rounded),
                      label: Text(
                        _working
                            ? 'Saving recovery file…'
                            : 'Save recovery file',
                      ),
                    ),
                  ),
                  if (widget.controller.recoveryFilePath
                      case final String path) ...<Widget>[
                    const SizedBox(height: 14),
                    SelectableText(
                      'Saved to: $path',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _UnlockScreen extends StatefulWidget {
  const _UnlockScreen({required this.controller});

  final LocalVaultController controller;

  @override
  State<_UnlockScreen> createState() => _UnlockScreenState();
}

class _UnlockScreenState extends State<_UnlockScreen> {
  final TextEditingController _passphrase = TextEditingController();
  bool _working = false;

  @override
  void dispose() {
    _passphrase.dispose();
    super.dispose();
  }

  Future<void> _unlockDevice() async {
    setState(() => _working = true);
    try {
      await widget.controller.unlockWithDeviceKey();
    } catch (error) {
      _showMessage(error.toString());
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _importRecoveryFile() async {
    if (_passphrase.text.runes.length < 12) {
      _showMessage('Enter the recovery passphrase first.');
      return;
    }

    setState(() => _working = true);
    try {
      const XTypeGroup typeGroup = XTypeGroup(
        label: 'Dayfold recovery file',
        extensions: <String>['json'],
      );
      final XFile? file = await openFile(
        acceptedTypeGroups: <XTypeGroup>[typeGroup],
      );
      if (file == null) return;

      final String recoveryPhrase = _passphrase.text;
      _passphrase.clear();
      await widget.controller.unlockWithRecoveryFile(
        envelopeJson: await file.readAsString(),
        recoveryPassphrase: recoveryPhrase,
      );
    } catch (error) {
      _showMessage(error.toString());
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(32),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const _BrandMark(),
                  const SizedBox(height: 52),
                  Text(
                    'Welcome back.',
                    style: theme.textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Your local vault is locked. Unlock it with this device or '
                    'use your recovery file.',
                    style: theme.textTheme.bodyLarge?.copyWith(height: 1.5),
                  ),
                  const SizedBox(height: 24),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _working ? null : _unlockDevice,
                      icon: const Icon(Icons.fingerprint_rounded),
                      label: const Text('Unlock this device'),
                    ),
                  ),
                  const SizedBox(height: 30),
                  const Divider(),
                  const SizedBox(height: 20),
                  Text(
                    'Recover with your key file',
                    style: theme.textTheme.titleMedium,
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _passphrase,
                    obscureText: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      labelText: 'Recovery passphrase',
                    ),
                  ),
                  const SizedBox(height: 14),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: _working ? null : _importRecoveryFile,
                      icon: const Icon(Icons.file_open_outlined),
                      label: const Text('Choose recovery file'),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    'The recovery file contains the key, not the journal '
                    'database. On a new installation it will unlock an empty '
                    'journal until encrypted data backup is available.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ErrorScreen extends StatelessWidget {
  const _ErrorScreen({required this.controller});

  final LocalVaultController controller;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const _BrandMark(),
                  const SizedBox(height: 42),
                  Icon(
                    Icons.warning_amber_rounded,
                    size: 40,
                    color: theme.colorScheme.error,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Dayfold could not open your vault.',
                    style: theme.textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    controller.errorMessage ??
                        'An unknown storage error occurred.',
                    style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
                  ),
                  const SizedBox(height: 24),
                  FilledButton(
                    onPressed: controller.initialize,
                    child: const Text('Try again'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _BrandMark extends StatelessWidget {
  const _BrandMark();

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Container(
          width: 42,
          height: 42,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: colors.primary,
            borderRadius: BorderRadius.circular(13),
          ),
          child: Text(
            'D.',
            style: Theme.of(context).textTheme.titleLarge?.copyWith(
              color: colors.onPrimary,
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
        const SizedBox(width: 12),
        Text(
          'Dayfold',
          style: Theme.of(context).textTheme.titleLarge
              ?.copyWith(fontWeight: FontWeight.w700),
        ),
      ],
    );
  }
}

Future<void> _saveRecoveryFile(
  BuildContext context,
  LocalVaultController controller,
) async {
  final String suggestedName =
      'Dayfold-Recovery-${controller.activeVaultId}.json';
  String? path;

  if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
    const XTypeGroup typeGroup = XTypeGroup(
      label: 'Dayfold recovery file',
      extensions: <String>['json'],
      mimeTypes: <String>['application/json'],
    );
    final FileSaveLocation? location = await getSaveLocation(
      acceptedTypeGroups: <XTypeGroup>[typeGroup],
      suggestedName: suggestedName,
    );
    path = location?.path;
  } else {
    final Directory? downloads = await getDownloadsDirectory();
    if (downloads == null) {
      throw StateError(
        'A Downloads directory is not available on this device.',
      );
    }
    path = '${downloads.path}${Platform.pathSeparator}$suggestedName';
  }

  if (path == null) return;
  await controller.exportRecoveryEnvelope(destinationPath: path);
}
