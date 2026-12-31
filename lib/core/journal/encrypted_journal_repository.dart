import 'dart:convert';
import 'dart:math' as math;

import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart';

import '../database/dayfold_database.dart';
import '../vault/vault_database_session.dart';
import '../vault/vault_session_manager.dart';
import 'journal_entry.dart';

/// Reads and writes journal entries using the active vault's entries key.
///
/// Titles and bodies are encrypted together before they enter Drift. The
/// database stores only opaque IDs, timestamps, revision metadata and the
/// authenticated ciphertext envelope.
final class EncryptedJournalRepository {
  EncryptedJournalRepository({
    required this._databaseSession,
    required this._vaultSession,
    Xchacha20? cipher,
  }) : _cipher = cipher ?? Xchacha20.poly1305Aead();

  static const int _payloadVersion = 1;
  static const String _cipherName = 'xchacha20-poly1305';

  final VaultDatabaseSession _databaseSession;
  final VaultSessionManager _vaultSession;
  final Xchacha20 _cipher;

  Future<List<JournalEntry>> listEntries() async {
    final DayfoldDatabase database = _databaseSession.database;
    final List<JournalEntryRow> rows =
        await (database.select(database.journalEntries)
              ..where((JournalEntries table) => table.isDeleted.equals(false))
              ..orderBy(<OrderingTerm Function(JournalEntries)>[
                (JournalEntries table) => OrderingTerm.desc(table.updatedAt),
              ]))
            .get();

    final List<JournalEntry> entries = <JournalEntry>[];
    for (final JournalEntryRow row in rows) {
      entries.add(await _decryptRow(row));
    }
    return entries;
  }

  /// Saves the editor's current contents as a durable encrypted draft.
  ///
  /// A draft is a normal encrypted journal row with an explicit draft flag.
  /// This means interruption recovery does not depend on a plaintext sidecar,
  /// a cloud connection or a separate key. Passing an existing entry updates
  /// that row and preserves its opaque ID and creation timestamp.
  Future<JournalEntry> saveDraft({
    JournalEntry? entry,
    required String title,
    required String body,
  }) async {
    _validateDraftContent(title: title, body: body);

    final String id = entry?.id ?? _newOpaqueId();
    final DateTime now = DateTime.now().toUtc();
    final Uint8List encryptedPayload = await _encryptPayload(
      entryId: id,
      title: title.trim(),
      body: body,
    );
    final DayfoldDatabase database = _databaseSession.database;

    return database.transaction<JournalEntry>(() async {
      if (entry == null) {
        await database
            .into(database.journalEntries)
            .insert(
              JournalEntriesCompanion.insert(
                id: id,
                encryptedPayload: encryptedPayload,
                createdAt: now,
                updatedAt: now,
                isDraft: const Value<bool>(true),
              ),
            );

        return JournalEntry(
          id: id,
          title: title.trim(),
          body: body,
          createdAt: now,
          updatedAt: now,
          revision: 1,
          isDraft: true,
        );
      }

      final int changed =
          await (database.update(
            database.journalEntries,
          )..where((JournalEntries table) => table.id.equals(entry.id))).write(
            JournalEntriesCompanion(
              encryptedPayload: Value<Uint8List>(encryptedPayload),
              updatedAt: Value<DateTime>(now),
              revision: Value<int>(entry.revision + 1),
              isDraft: const Value<bool>(true),
              isDeleted: const Value<bool>(false),
            ),
          );

      if (changed != 1) {
        throw StateError('The journal entry no longer exists.');
      }

      return JournalEntry(
        id: entry.id,
        title: title.trim(),
        body: body,
        createdAt: entry.createdAt,
        updatedAt: now,
        revision: entry.revision + 1,
        isDraft: true,
      );
    });
  }

  Future<JournalEntry> createEntry({
    required String title,
    required String body,
  }) async {
    _validateContent(title: title, body: body);

    final String id = _newOpaqueId();
    final DateTime now = DateTime.now().toUtc();
    final Uint8List encryptedPayload = await _encryptPayload(
      entryId: id,
      title: title.trim(),
      body: body,
    );

    final DayfoldDatabase database = _databaseSession.database;
    await database
        .into(database.journalEntries)
        .insert(
          JournalEntriesCompanion.insert(
            id: id,
            encryptedPayload: encryptedPayload,
            createdAt: now,
            updatedAt: now,
          ),
        );

    return JournalEntry(
      id: id,
      title: title.trim(),
      body: body,
      createdAt: now,
      updatedAt: now,
      revision: 1,
    );
  }

  /// Completes an existing entry or draft after the user explicitly saves it.
  Future<JournalEntry> updateEntry({
    required JournalEntry entry,
    required String title,
    required String body,
  }) async {
    _validateContent(title: title, body: body);

    final DateTime now = DateTime.now().toUtc();
    final Uint8List encryptedPayload = await _encryptPayload(
      entryId: entry.id,
      title: title.trim(),
      body: body,
    );
    final DayfoldDatabase database = _databaseSession.database;

    final int changed =
        await (database.update(
          database.journalEntries,
        )..where((JournalEntries table) => table.id.equals(entry.id))).write(
          JournalEntriesCompanion(
            encryptedPayload: Value<Uint8List>(encryptedPayload),
            updatedAt: Value<DateTime>(now),
            revision: Value<int>(entry.revision + 1),
            isDraft: const Value<bool>(false),
            isDeleted: const Value<bool>(false),
          ),
        );

    if (changed != 1) {
      throw StateError('The journal entry no longer exists.');
    }

    return JournalEntry(
      id: entry.id,
      title: title.trim(),
      body: body,
      createdAt: entry.createdAt,
      updatedAt: now,
      revision: entry.revision + 1,
    );
  }

  Future<void> deleteEntry({required String entryId}) async {
    final DayfoldDatabase database = _databaseSession.database;
    await (database.update(database.journalEntries)
          ..where((JournalEntries table) => table.id.equals(entryId)))
        .write(const JournalEntriesCompanion(isDeleted: Value<bool>(true)));
  }

  Future<Uint8List> _encryptPayload({
    required String entryId,
    required String title,
    required String body,
  }) async {
    final Uint8List clearText = Uint8List.fromList(
      utf8.encode(jsonEncode(<String, Object?>{'title': title, 'body': body})),
    );
    final Uint8List keyBytes = await _vaultSession.derivePurposeKey(
      purpose: 'entries',
    );

    try {
      final List<int> associatedData = _associatedData(entryId);
      final SecretBox box = await _cipher.encrypt(
        clearText,
        secretKey: SecretKey(keyBytes),
        aad: associatedData,
      );
      final Map<String, Object?> envelope = <String, Object?>{
        'version': _payloadVersion,
        'cipher': _cipherName,
        'nonce': _encode(box.nonce),
        'cipherText': _encode(box.cipherText),
        'mac': _encode(box.mac.bytes),
      };
      return Uint8List.fromList(utf8.encode(jsonEncode(envelope)));
    } finally {
      clearText.fillRange(0, clearText.length, 0);
      keyBytes.fillRange(0, keyBytes.length, 0);
    }
  }

  Future<JournalEntry> _decryptRow(JournalEntryRow row) async {
    final Map<String, Object?> envelope;
    try {
      final Object? decoded = jsonDecode(utf8.decode(row.encryptedPayload));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid encrypted entry envelope.');
      }
      envelope = Map<String, Object?>.from(decoded);
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('Invalid encrypted entry envelope.');
    }

    if (envelope['version'] != _payloadVersion ||
        envelope['cipher'] != _cipherName) {
      throw const FormatException('Unsupported encrypted entry format.');
    }

    final List<int> nonce = _decode(
      envelope['nonce'],
      expectedLength: 24,
      field: 'nonce',
    );
    final List<int> cipherText = _decode(
      envelope['cipherText'],
      expectedLength: null,
      field: 'ciphertext',
    );
    final List<int> mac = _decode(
      envelope['mac'],
      expectedLength: 16,
      field: 'authentication tag',
    );
    final Uint8List keyBytes = await _vaultSession.derivePurposeKey(
      purpose: 'entries',
    );

    try {
      final Uint8List clearText = Uint8List.fromList(
        await _cipher.decrypt(
          SecretBox(cipherText, nonce: nonce, mac: Mac(mac)),
          secretKey: SecretKey(keyBytes),
          aad: _associatedData(row.id),
        ),
      );
      try {
        final Object? decoded = jsonDecode(utf8.decode(clearText));
        if (decoded is! Map<String, dynamic> ||
            decoded['title'] is! String ||
            decoded['body'] is! String) {
          throw const FormatException('Invalid decrypted journal entry.');
        }

        return JournalEntry(
          id: row.id,
          title: decoded['title'] as String,
          body: decoded['body'] as String,
          createdAt: row.createdAt,
          updatedAt: row.updatedAt,
          revision: row.revision,
          isDraft: row.isDraft,
        );
      } finally {
        clearText.fillRange(0, clearText.length, 0);
      }
    } finally {
      keyBytes.fillRange(0, keyBytes.length, 0);
    }
  }

  static List<int> _associatedData(String entryId) =>
      utf8.encode('dayfold:journal-entry:v1:$entryId');

  static String _encode(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');

  static List<int> _decode(
    Object? value, {
    required int? expectedLength,
    required String field,
  }) {
    if (value is! String || !RegExp(r'^[A-Za-z0-9_-]*$').hasMatch(value)) {
      throw FormatException('Invalid encrypted entry $field.');
    }
    try {
      final List<int> bytes = base64Url.decode(base64Url.normalize(value));
      if ((expectedLength != null && bytes.length != expectedLength) ||
          _encode(bytes) != value) {
        throw FormatException('Invalid encrypted entry $field length.');
      }
      return bytes;
    } on FormatException {
      rethrow;
    } catch (_) {
      throw FormatException('Invalid encrypted entry $field.');
    }
  }

  static void _validateDraftContent({
    required String title,
    required String body,
  }) {
    if (title.trim().length > 200) {
      throw ArgumentError.value(
        title,
        'title',
        'Title must be 200 characters or fewer.',
      );
    }
    if (utf8.encode(body).length > 1024 * 1024) {
      throw ArgumentError.value(
        body,
        'body',
        'Entry body must be 1 MiB or smaller.',
      );
    }
  }

  static void _validateContent({required String title, required String body}) {
    if (title.trim().isEmpty) {
      throw ArgumentError.value(title, 'title', 'A title is required.');
    }
    if (title.trim().length > 200) {
      throw ArgumentError.value(
        title,
        'title',
        'Title must be 200 characters or fewer.',
      );
    }
    if (body.trim().isEmpty) {
      throw ArgumentError.value(body, 'body', 'Write something before saving.');
    }
    if (utf8.encode(body).length > 1024 * 1024) {
      throw ArgumentError.value(
        body,
        'body',
        'Entry body must be 1 MiB or smaller.',
      );
    }
  }

  static String _newOpaqueId() {
    final math.Random random = math.Random.secure();
    final List<int> bytes = List<int>.generate(
      18,
      (_) => random.nextInt(256),
      growable: false,
    );
    return base64Url.encode(bytes).replaceAll('=', '');
  }
}
