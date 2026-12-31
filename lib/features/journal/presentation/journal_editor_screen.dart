import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../core/journal/journal_entry.dart';
import '../../../core/vault/local_vault_controller.dart';

class JournalEditorScreen extends StatefulWidget {
  const JournalEditorScreen({super.key, required this.controller, this.entry});

  final LocalVaultController controller;
  final JournalEntry? entry;

  @override
  State<JournalEditorScreen> createState() => _JournalEditorScreenState();
}

class _JournalEditorScreenState extends State<JournalEditorScreen>
    with WidgetsBindingObserver {
  late final TextEditingController _title;
  late final TextEditingController _body;
  JournalEntry? _workingEntry;

  Timer? _autoSaveTimer;
  Future<void> _saveQueue = Future<void>.value();
  int _editVersion = 0;
  int _lastSavedVersion = 0;
  bool _saving = false;
  bool _allowPop = false;
  String _saveStatus = 'Changes save automatically after a short pause.';

  bool get _isEditing => widget.entry != null;

  @override
  void initState() {
    super.initState();
    _workingEntry = widget.entry;
    _title = TextEditingController(text: widget.entry?.title ?? '');
    _body = TextEditingController(text: widget.entry?.body ?? '');
    _title.addListener(_onChanged);
    _body.addListener(_onChanged);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      unawaited(_flushDraftOnBackground());
    }
  }

  Future<void> _flushDraftOnBackground() async {
    try {
      await _flushPendingDraft();
    } catch (_) {
      if (mounted) {
        setState(
          () => _saveStatus = 'Draft not saved yet. Reopen Dayfold to retry.',
        );
      }
    }
  }

  void _onChanged() {
    if (_saving) return;
    _editVersion++;
    setState(() => _saveStatus = 'Unsaved changes');
    _autoSaveTimer?.cancel();
    _autoSaveTimer = Timer(const Duration(milliseconds: 900), _queueDraftSave);
  }

  void _queueDraftSave() {
    final int version = _editVersion;
    final String title = _title.text;
    final String body = _body.text;

    _saveQueue = _saveQueue.then<void>(
      (_) async {
        await _persistDraftSnapshot(version, title, body);
      },
      onError: (Object _) async {
        await _persistDraftSnapshot(version, title, body);
      },
    );
  }

  Future<bool> _persistDraftSnapshot(
    int version,
    String title,
    String body,
  ) async {
    if (!mounted) return false;
    if (version != _editVersion) return true;

    // Do not create an empty record merely because the user opened and closed
    // a new editor. Existing entries may be deliberately cleared while editing.
    if (_workingEntry == null && title.trim().isEmpty && body.trim().isEmpty) {
      _lastSavedVersion = version;
      return true;
    }

    setState(() => _saveStatus = 'Saving securely…');
    try {
      final JournalEntry saved = await widget.controller.journalRepository
          .saveDraft(entry: _workingEntry, title: title, body: body);
      _workingEntry = saved;
      _lastSavedVersion = version;
      if (mounted && version == _editVersion) {
        setState(() => _saveStatus = 'Saved on this device');
      }
      return true;
    } catch (error) {
      if (mounted && version == _editVersion) {
        setState(() => _saveStatus = 'Could not save draft');
        _showMessage('Draft could not be saved: $error');
      }
      return false;
    }
  }

  Future<void> _flushPendingDraft() async {
    _autoSaveTimer?.cancel();

    Future<void> persistLatestDraft() async {
      if (_lastSavedVersion < _editVersion) {
        final int version = _editVersion;
        final bool saved = await _persistDraftSnapshot(
          version,
          _title.text,
          _body.text,
        );
        if (!saved) {
          throw StateError('Dayfold could not save the current draft.');
        }
      }
    }

    // Queue the flush itself so a simultaneous lifecycle callback and editor
    // close cannot create duplicate draft rows or race the entry revision.
    // A previous failed write must not prevent a later explicit retry.
    final Future<void> flush = _saveQueue.then<void>(
      (_) => persistLatestDraft(),
      onError: (Object _) => persistLatestDraft(),
    );
    _saveQueue = flush;
    await flush;
  }

  Future<void> _save() async {
    if (_title.text.trim().isEmpty) {
      _showMessage('Add a title before saving.');
      return;
    }
    if (_body.text.trim().isEmpty) {
      _showMessage('Write something before saving.');
      return;
    }

    setState(() => _saving = true);
    _autoSaveTimer?.cancel();
    try {
      // Flush any pending edits before marking the entry complete.
      await _flushPendingDraft();

      if (_workingEntry != null) {
        _workingEntry = await widget.controller.journalRepository.updateEntry(
          entry: _workingEntry!,
          title: _title.text,
          body: _body.text,
        );
      } else {
        _workingEntry = await widget.controller.journalRepository.createEntry(
          title: _title.text,
          body: _body.text,
        );
      }

      _lastSavedVersion = _editVersion;
      if (mounted) Navigator.of(context).pop(true);
    } catch (error) {
      _showMessage(error.toString());
    } finally {
      if (mounted && !_allowPop) setState(() => _saving = false);
    }
  }

  Future<void> _close() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await _flushPendingDraft();
      if (!mounted) return;
      _allowPop = true;
      Navigator.of(context).pop(_workingEntry != null);
    } catch (error) {
      _showMessage(
        'Dayfold kept the editor open because the draft was not saved. $error',
      );
      if (mounted) setState(() => _saving = false);
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _autoSaveTimer?.cancel();
    _title.removeListener(_onChanged);
    _body.removeListener(_onChanged);
    _title.dispose();
    _body.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    return PopScope<bool>(
      canPop: _allowPop,
      onPopInvokedWithResult: (bool didPop, bool? result) {
        if (!didPop) unawaited(_close());
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(_isEditing ? 'Edit entry' : 'New entry'),
          leading: IconButton(
            tooltip: 'Close editor',
            onPressed: _saving ? null : _close,
            icon: const Icon(Icons.close_rounded),
          ),
          actions: <Widget>[
            TextButton.icon(
              onPressed: _saving ? null : _save,
              icon: const Icon(Icons.check_rounded),
              label: Text(_saving ? 'Saving…' : 'Save'),
            ),
            const SizedBox(width: 8),
          ],
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 820),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(28, 24, 28, 32),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    TextField(
                      controller: _title,
                      enabled: !_saving,
                      maxLength: 200,
                      textCapitalization: TextCapitalization.sentences,
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                      decoration: const InputDecoration(
                        hintText: 'Give this day a title',
                        border: InputBorder.none,
                        counterText: '',
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: <Widget>[
                        Icon(
                          Icons.lock_outline_rounded,
                          size: 16,
                          color: colors.primary,
                        ),
                        const SizedBox(width: 7),
                        Text(
                          'Encrypted before it is saved',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                        const Spacer(),
                        Flexible(
                          child: Text(
                            _saveStatus,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.end,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    Expanded(
                      child: TextField(
                        controller: _body,
                        enabled: !_saving,
                        expands: true,
                        minLines: null,
                        maxLines: null,
                        textAlignVertical: TextAlignVertical.top,
                        keyboardType: TextInputType.multiline,
                        textCapitalization: TextCapitalization.sentences,
                        style: theme.textTheme.bodyLarge?.copyWith(
                          height: 1.65,
                        ),
                        decoration: const InputDecoration(
                          hintText: 'What is on your mind?',
                          border: InputBorder.none,
                          alignLabelWithHint: true,
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Dayfold saves drafts on this device after a short pause. '
                      'Select Save when the entry is complete.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
