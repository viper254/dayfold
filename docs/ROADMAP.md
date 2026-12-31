# Dayfold — Development Roadmap

**Status:** Initial delivery plan  
**Source of truth:** [Project specification](PROJECT_SPEC.md)

## Delivery rules

- Follow phase order; do not begin cloud sync before the encrypted local foundation is demonstrated.
- Every phase has observable exit criteria.
- Keep changes small and reviewable.
- Add tests with each feature.
- Record unverified assumptions and platform gaps.
- Never claim a build, test or security property that has not been verified.

## Phase 0 — Technical foundation

### Current implementation status

- **0A:** Flutter shell and Android, Windows and Linux package builds are in the repository. These are development builds, not public releases.
- **0B:** encrypted SQLite selection and Linux persistence/reopen tests are implemented. Native database runtime coverage on Android and Windows remains outstanding.
- **0C:** the recovery-envelope primitive, platform secure-storage adapter, vault session coordinator and encrypted database-session integration are implemented with tests. Linux CI exercises the encrypted database lifecycle. A dedicated workflow has been added to test secure-storage write/read/isolation/delete on an Android emulator, Windows runner and Linux GNOME Keyring; its first results are pending. Native encrypted-database runtime tests on Android and Windows, physical Android device validation and a complete clean-install acceptance drill remain outstanding.

### 0A. Repository and application shell
- Flutter project metadata and lint configuration.
- Android, Windows and Linux targets.
- Dayfold theme tokens and responsive application shell.
- Basic widget test and GitHub Actions validation.

### 0B. Local persistence proof
- Drift database setup and migrations.
- SQLite3MultipleCiphers build configuration.
- Runtime cipher verification.
- Database open/close/reopen tests on all three targets.

### 0C. Vault and secure-storage proof
- Random vault key generation.
- OS-protected device key material.
- Versioned recovery envelope.
- Payload encryption/decryption tests.
- Fresh-install recovery test.

**Exit criteria:** the same encrypted test vault can be created, closed and reopened on Android, Windows and Linux; a second clean installation can recover it with the recovery mechanism.

## Phase 1 — Offline journal MVP

**Status: first functional slice in review.**

- Implemented in the current development increment: local vault onboarding, recovery-key export, device-key unlock, encrypted entry create/read/edit and soft delete.
- Entry titles and bodies are encrypted with an entry-specific authenticated-encryption envelope before being written to Drift.
- Journal database and vault profile use the platform application-support directory; device keys remain in OS secure storage.
- The editor now debounces changes into encrypted draft rows in the same encrypted database. Drafts remain visible and resumable after restart; app backgrounding and editor close flush pending text. Explicit Save marks a draft complete. The debounce window means a sudden process kill before the first draft write can still lose the latest keystrokes.
- Encrypted full-journal backup and clean-install restore are implemented in format v1, with a 128 MiB database limit. The backup includes the encrypted SQLite database and recovery envelope; attachments are not implemented and are not included. Physical-device and cross-platform runtime acceptance tests remain outstanding.
- Local search, tags, calendar history, attachments, entry export/import and the full offline acceptance test remain outstanding.
- The recovery JSON contains the wrapped vault key only. It is not a copy of journal entries; importing it on a clean installation without the encrypted database opens an empty journal.
- No cloud service or network connection is required by this slice.

**Remaining exit criteria:** search, tags, calendar, attachments, entry export/import, platform runtime coverage and an end-to-end offline acceptance test.

## Phase 2 — BYOC cloud foundation

- Provider-independent object-store and change-feed contracts.
- OAuth and OS-secure token storage.
- Google Drive adapter.
- Immutable encrypted operations and idempotent upload.
- Cursor persistence and retry policy.
- Cross-device vault recovery/pairing.
- Conflict detection and resolution.
- Independent encrypted snapshots and restore.

**Exit criteria:** two devices synchronise through Google Drive, concurrent edits are preserved, and a verified snapshot restores to a clean installation.

## Phase 3 — Provider expansion

Implement and test OneDrive, Dropbox, WebDAV and S3-compatible storage as separate increments. Each adapter must pass common contract tests and document provider limitations.

## Phase 4 — Optional managed cloud

- Supabase server-side schema and RLS.
- Managed authentication and device lifecycle.
- Encrypted operation/snapshot storage.
- Server-verified paid entitlement.
- Quotas, retention, observability and account deletion/export workflows.

Supabase is not introduced into the core application's local-only or BYOC paths.

## Phase 5 — Production release

- Android APK/AAB.
- Windows installer and portable ZIP.
- Linux DEB.
- Native-host CI packaging.
- Upgrade and migration tests.
- Security review and recovery drills.
- User-facing privacy, backup and support documentation.

macOS remains a future target after the three initial platforms are stable.
