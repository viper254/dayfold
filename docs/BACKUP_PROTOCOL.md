# Dayfold — Encrypted Backup Format v1

**Status:** Phase 1 implementation increment; not a security audit.

## Purpose

A Dayfold backup is a portable, single-file snapshot of one local journal database. It is separate from synchronisation:

- A backup is a point-in-time snapshot intended for safekeeping and restore.
- A sync service, when implemented, will exchange encrypted changes between devices.
- Deleting an entry or disconnecting a provider must not silently delete historical backup files.

The current backup includes the encrypted SQLite journal database and the vault's password-wrapped recovery envelope. It does not include future attachments, because attachments are not implemented yet.

## File format

- Extension: `.dayfold-backup`
- Container: UTF-8 JSON with base64url-encoded binary fields.
- Format identifier: `dayfold-encrypted-backup`
- Format version: `1`
- Database cipher: XChaCha20-Poly1305.
- Backup key: 32-byte key derived from the master vault key using the existing `backups` HKDF purpose label.
- Recovery: the existing versioned Argon2id/XChaCha20-Poly1305 recovery envelope is embedded in the file.

The encrypted database bytes are encrypted again with the purpose-specific backup key. The additional authenticated-encryption layer protects the backup payload as one object and authenticates its interpretation metadata. The associated data binds the payload to the format version, opaque vault ID and canonical UTC creation timestamp.

The following metadata remains visible in the container: format/version, cipher name, opaque vault ID, backup creation time and the recovery envelope's versioned KDF/cipher parameters. Journal titles, bodies and database rows are not stored in plaintext in the backup file. The recovery passphrase and unwrapped master key are never serialized.

## Export procedure

1. The user selects a destination file.
2. Dayfold derives the `backups` key from the active vault session.
3. Dayfold checkpoints the SQLite WAL and closes the encrypted database.
4. Dayfold reads the now-closed encrypted database file and creates the authenticated backup container.
5. The output is written to a temporary file and renamed into place. If a destination already exists, the prior file is retained during the replacement attempt.
6. Dayfold reopens the local database and restores the in-memory journal session, including when export fails.

A failed checkpoint or non-empty WAL sidecar aborts export. Dayfold must never produce an incomplete snapshot by copying only the main database file while committed data remains in the WAL.

## Restore procedure

Restore is allowed only on an installation with no existing vault profile and no non-empty journal database.

1. Parse the container with strict format, version, vault ID, timestamp, nonce, tag and size validation.
2. Open the embedded recovery envelope with the user's recovery passphrase.
3. Derive the `backups` key and authenticate/decrypt the database payload.
4. Stage the still-encrypted SQLite database in the local application-support directory.
5. Open the staged database with the derived database key and expected SQLite cipher.
6. Run `PRAGMA integrity_check`, verify the Dayfold journal table exists, and read the journal rows through the authenticated entry repository.
7. Only after validation, atomically install the database, write the local vault profile, store a device-protected key and open the restored journal.

Any failed restore removes only the new staged/installed files and the new device-key record. Existing vaults and non-empty databases are never replaced by this restore flow.

## Limits and known gaps

- The current implementation caps the encrypted SQLite database at **128 MiB** to bound in-memory encryption/decryption work.
- Attachments are not implemented and are therefore not part of this backup format.
- Backup export requires the vault to be unlocked on the source device.
- Restore requires the recovery passphrase embedded as a wrapped-key mechanism; Dayfold cannot reset it.
- The backup is a snapshot. Later journal edits do not update an already-created file.
- Keep backup files away from the device that contains the live journal. A file stored only on the same device is not protection against device loss.
- This format has no cloud upload, sync, retention service or subscription dependency.
- Version 1 parameters are fixed. A future format version must define an explicit migration path and continue rejecting untrusted KDF costs before expensive derivation.

## User-facing warning

The recovery passphrase is required to restore the backup. Anyone who has both the backup file and its recovery passphrase may be able to restore the journal. Store the file and passphrase separately. Loss of the passphrase and all authorised devices can make the vault unrecoverable.

## Validation still required

- Exercise backup creation and clean-install restore on physical Android, Windows and Linux devices.
- Verify file replacement and interrupted-write behavior on each platform.
- Test snapshots with larger databases near the supported size limit.
- Complete independent cryptographic and application security review before making production-security claims.
