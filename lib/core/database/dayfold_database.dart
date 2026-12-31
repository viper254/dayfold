import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';

part 'dayfold_database.g.dart';

/// Journal records store authenticated ciphertext, never plaintext entry text.
///
/// The database key must be a 32-byte purpose-derived key encoded as unpadded
/// base64url (43 characters). It must be obtained from the vault/key manager;
/// this class must not generate, persist or log key material.
@DataClassName('JournalEntryRow')
class JournalEntries extends Table {
  TextColumn get id => text()();

  BlobColumn get encryptedPayload => blob()();

  DateTimeColumn get createdAt => dateTime()();

  DateTimeColumn get updatedAt => dateTime()();

  IntColumn get revision => integer().withDefault(const Constant(1))();

  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();

  /// True while the user is still composing an entry. The encrypted payload
  /// uses the same authenticated envelope as a completed entry.
  BoolColumn get isDraft => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => <Column>{id};
}

@DriftDatabase(tables: <Type>[JournalEntries])
final class DayfoldDatabase extends _$DayfoldDatabase {
  DayfoldDatabase({required File file, required String databaseKey})
    : super(_openEncryptedExecutor(file, databaseKey));

  @override
  int get schemaVersion => 2;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (Migrator migrator) async {
      await migrator.createAll();
    },
    onUpgrade: (Migrator migrator, int from, int to) async {
      if (from < 2) {
        // Existing encrypted rows become completed entries by default.
        await migrator.addColumn(journalEntries, journalEntries.isDraft);
      }
    },
  );
}

QueryExecutor _openEncryptedExecutor(File file, String databaseKey) {
  // Restrict the interpolated PRAGMA value to a fixed, SQL-safe base64url
  // representation. Arbitrary strings and passphrases are not accepted here.
  if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(databaseKey)) {
    throw ArgumentError.value(
      databaseKey,
      'databaseKey',
      'Expected an unpadded base64url encoding of 32 key bytes.',
    );
  }

  return NativeDatabase(
    file,
    setup: (database) {
      // Select the cipher explicitly so the on-disk format does not depend
      // on SQLite3MultipleCiphers changing its build-time default.
      database.execute("PRAGMA cipher = 'chacha20'");
      final cipherRows = database.select('PRAGMA cipher');
      final Object? selectedCipher = cipherRows.isEmpty
          ? null
          : cipherRows.first.values.first;
      if (selectedCipher != 'chacha20') {
        throw UnsupportedError(
          'Dayfold requires the SQLite3MultipleCiphers chacha20 cipher. '
          'The expected encrypted SQLite configuration is unavailable.',
        );
      }

      // This is a purpose-derived random key, not a human password.
      // It must be configured before any schema or data query.
      database.execute("PRAGMA key = '$databaseKey'");

      // Force SQLite to read the schema now. A wrong key must fail during
      // connection setup, before Drift can expose any rows.
      database.select('SELECT COUNT(*) FROM sqlite_master');
    },
  );
}
