import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/journal/journal_entry.dart';
import '../../../core/vault/local_vault_controller.dart';
import 'journal_editor_screen.dart';

class JournalHomeScreen extends StatefulWidget {
  const JournalHomeScreen({super.key, required this.controller});

  final LocalVaultController controller;

  @override
  State<JournalHomeScreen> createState() => _JournalHomeScreenState();
}

class _JournalHomeScreenState extends State<JournalHomeScreen> {
  List<JournalEntry> _entries = <JournalEntry>[];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadEntries();
  }

  Future<void> _loadEntries() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final List<JournalEntry> entries = await widget
          .controller
          .journalRepository
          .listEntries();
      if (!mounted) return;
      setState(() {
        _entries = entries;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error.toString();
        _loading = false;
      });
    }
  }

  Future<void> _createEntry() async {
    final bool? changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (BuildContext context) =>
            JournalEditorScreen(controller: widget.controller),
      ),
    );
    if (changed == true) await _loadEntries();
  }

  Future<void> _editEntry(JournalEntry entry) async {
    final bool? changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (BuildContext context) =>
            JournalEditorScreen(controller: widget.controller, entry: entry),
      ),
    );
    if (changed == true) await _loadEntries();
  }

  Future<void> _exportBackup() async {
    try {
      const XTypeGroup typeGroup = XTypeGroup(
        label: 'Dayfold encrypted backup',
        extensions: <String>['dayfold-backup'],
        mimeTypes: <String>['application/octet-stream'],
      );
      final String suggestedName =
          'Dayfold-Backup-${DateTime.now().toUtc().toIso8601String().replaceAll(':', '-')}.dayfold-backup';
      String? destinationPath;

      if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
        final FileSaveLocation? location = await getSaveLocation(
          acceptedTypeGroups: <XTypeGroup>[typeGroup],
          suggestedName: suggestedName,
        );
        destinationPath = location?.path;
      } else {
        final Directory? downloads = await getDownloadsDirectory();
        if (downloads == null) {
          throw StateError(
            'A Downloads directory is not available on this device.',
          );
        }
        destinationPath =
            '${downloads.path}${Platform.pathSeparator}$suggestedName';
      }

      if (destinationPath == null) return;
      await widget.controller.exportEncryptedBackup(
        destinationPath: destinationPath,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Encrypted backup saved to $destinationPath')),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(error.toString())));
      }
    }
  }

  Future<void> _deleteEntry(JournalEntry entry) async {
    final bool confirmed =
        await showDialog<bool>(
          context: context,
          builder: (BuildContext context) => AlertDialog(
            title: const Text('Move this entry to the trash?'),
            content: const Text(
              'The entry will disappear from your journal. This prototype '
              'does not yet include a trash or restore screen.',
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Delete entry'),
              ),
            ],
          ),
        ) ??
        false;
    if (!mounted || !confirmed) return;

    try {
      await widget.controller.journalRepository.deleteEntry(entryId: entry.id);
      await _loadEntries();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(error.toString())));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Dayfold'),
        actions: <Widget>[
          IconButton(
            tooltip: 'Export encrypted backup',
            onPressed: _exportBackup,
            icon: const Icon(Icons.backup_outlined),
          ),
          IconButton(
            tooltip: 'Lock vault',
            onPressed: () async {
              try {
                await widget.controller.lock();
              } catch (error) {
                if (context.mounted) {
                  ScaffoldMessenger.of(context)
                      .showSnackBar(SnackBar(content: Text(error.toString())));
                }
              }
            },
            icon: const Icon(Icons.lock_outline_rounded),
          ),
          const SizedBox(width: 8),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _createEntry,
        icon: const Icon(Icons.edit_rounded),
        label: const Text('New entry'),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 900),
            child: RefreshIndicator(
              onRefresh: _loadEntries,
              child: CustomScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: <Widget>[
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(28, 22, 28, 18),
                    sliver: SliverToBoxAdapter(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            'Your journal',
                            style: theme.textTheme.headlineMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.7,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            'Your days. Your thoughts. Your story.',
                            style: theme.textTheme.bodyLarge?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 18),
                          Row(
                            children: <Widget>[
                              Icon(
                                Icons.shield_outlined,
                                size: 18,
                                color: colors.primary,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                'Stored locally · encrypted at rest',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                          if (widget.controller.lastBackupPath
                              case final String backupPath) ...<Widget>[
                            const SizedBox(height: 10),
                            SelectableText(
                              'Last encrypted backup: $backupPath',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ],
                          if (widget
                              .controller
                              .importedKeyWithoutLocalDatabase) ...<Widget>[
                            const SizedBox(height: 18),
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: colors.tertiaryContainer,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Text(
                                'The recovery key was imported, but no local '
                                'journal database was found on this installation. '
                                'This journal starts empty. A separate encrypted '
                                'data backup is not available yet.',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: colors.onTertiaryContainer,
                                  height: 1.4,
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(height: 26),
                          Text(
                            _entries.isEmpty
                                ? 'Recent entries'
                                : '${_entries.length} ${_entries.length == 1 ? 'entry' : 'entries'}',
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (_loading)
                    const SliverFillRemaining(
                      hasScrollBody: false,
                      child: Center(child: CircularProgressIndicator()),
                    )
                  else if (_error != null)
                    SliverFillRemaining(
                      hasScrollBody: false,
                      child: _InlineError(
                        message: _error!,
                        onRetry: _loadEntries,
                      ),
                    )
                  else if (_entries.isEmpty)
                    SliverFillRemaining(
                      hasScrollBody: false,
                      child: _EmptyJournal(onCreate: _createEntry),
                    )
                  else
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 100),
                      sliver: SliverList.separated(
                        itemCount: _entries.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (BuildContext context, int index) {
                          final JournalEntry entry = _entries[index];
                          return Card(
                            clipBehavior: Clip.antiAlias,
                            child: ListTile(
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 20,
                                vertical: 10,
                              ),
                              title: Text(
                                entry.title.trim().isEmpty
                                    ? 'Untitled draft'
                                    : entry.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              subtitle: Padding(
                                padding: const EdgeInsets.only(top: 7),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: <Widget>[
                                    Text(
                                      entry.body.trim().isEmpty
                                          ? 'No text yet'
                                          : entry.body.replaceAll(
                                              RegExp(r'\s+'),
                                              ' ',
                                            ),
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    const SizedBox(height: 8),
                                    Row(
                                      children: <Widget>[
                                        if (entry.isDraft) ...<Widget>[
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 3,
                                            ),
                                            decoration: BoxDecoration(
                                              color: colors.secondaryContainer,
                                              borderRadius:
                                                  BorderRadius.circular(8),
                                            ),
                                            child: Text(
                                              'Draft',
                                              style: theme.textTheme.labelSmall
                                                  ?.copyWith(
                                                    color: colors
                                                        .onSecondaryContainer,
                                                    fontWeight: FontWeight.w600,
                                                  ),
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                        ],
                                        Text(
                                          MaterialLocalizations.of(context)
                                              .formatMediumDate(
                                                entry.updatedAt.toLocal(),
                                              ),
                                          style: theme.textTheme.labelSmall
                                              ?.copyWith(
                                                color: colors.onSurfaceVariant,
                                              ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              trailing: PopupMenuButton<String>(
                                tooltip: 'Entry actions',
                                onSelected: (String action) {
                                  if (action == 'edit') _editEntry(entry);
                                  if (action == 'delete') _deleteEntry(entry);
                                },
                                itemBuilder: (BuildContext context) =>
                                    const <PopupMenuEntry<String>>[
                                      PopupMenuItem<String>(
                                        value: 'edit',
                                        child: Text('Edit'),
                                      ),
                                      PopupMenuItem<String>(
                                        value: 'delete',
                                        child: Text('Delete'),
                                      ),
                                    ],
                              ),
                              onTap: () => _editEntry(entry),
                            ),
                          );
                        },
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

class _EmptyJournal extends StatelessWidget {
  const _EmptyJournal({required this.onCreate});

  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.menu_book_outlined,
              size: 52,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(height: 18),
            Text(
              'Your journal starts here.',
              style: theme.textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Write your first entry. It will be encrypted before it is saved.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: onCreate,
              icon: const Icon(Icons.edit_rounded),
              label: const Text('Write your first entry'),
            ),
          ],
        ),
      ),
    );
  }
}

class _InlineError extends StatelessWidget {
  const _InlineError({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(Icons.error_outline_rounded, size: 36),
            const SizedBox(height: 12),
            Text(message, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            OutlinedButton(onPressed: onRetry, child: const Text('Try again')),
          ],
        ),
      ),
    );
  }
}
