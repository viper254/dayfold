# Dayfold

**Your days. Your thoughts. Your story.**

Dayfold is a private, local-first personal journal for Android, Windows and Linux. It is designed around a simple principle: **your journal belongs to you**.

## Product modes

- **Local-only:** write, organise, search and export without an account or internet connection.
- **Personal cloud (BYOC):** connect storage that you control. Dayfold stores encrypted vault data there and supports backup and multi-device synchronisation.
- **Managed cloud:** an optional paid convenience service, planned for a later stage. Supabase will power this service only; it is not required by the free application.

## Platform targets

| Platform | Planned package |
|---|---|
| Android | APK / AAB |
| Windows | EXE installer; optional portable ZIP |
| Linux | DEB |
| macOS | Future target |

## Current status

The project has completed the initial technical foundation and is entering **Phase 1: offline journal MVP**. The current development increment adds local vault onboarding, recovery-key export, device unlock, and encrypted journal entry create/read/edit/delete. The editor now saves encrypted drafts locally after a short pause and flushes pending edits when the app is backgrounded or the editor closes. Drafts remain available after restart and can be completed with the explicit Save action. Encrypted full-journal backup and clean-install restore are now implemented in a development increment (128 MiB database limit; attachments are not included yet). Search, tags, calendar, attachments and cloud providers are still outstanding. The recovery file contains a wrapped vault key only; it is not a journal backup. Treat all current builds as development prototypes, not as approved storage for sensitive journal data.

## Engineering principles

1. Local writes must not wait for network requests.
2. Journal content and vault keys must never be uploaded in plaintext.
3. BYOC must not require a Dayfold account or Supabase.
4. Sync must preserve concurrent edits; no silent last-write-wins.
5. Backup and synchronisation are separate capabilities.
6. Export and recovery must remain available independently of a subscription.

## Repository guide

- [Project specification](docs/PROJECT_SPEC.md)
- [Architecture](docs/ARCHITECTURE.md)
- [Security model](docs/SECURITY.md)
- [Device key storage and native validation](docs/DEVICE_KEY_STORAGE.md)
- [Development roadmap](docs/ROADMAP.md)
- [Build and release process](docs/RELEASING.md)

## Development

The project uses Flutter and Dart. Install the Flutter SDK that matches the version policy in the project specification. This initial source-only scaffold does not yet commit generated native runner projects. Generate them once from the repository root, using the provisional Android application identifier `io.github.otieno2.dayfold`:

```bash
flutter create --platforms=android,linux,windows --org io.github.otieno2 --project-name dayfold --no-pub .
flutter doctor
flutter pub get
dart run build_runner build --delete-conflicting-outputs
flutter analyze
flutter test
```

The application identifier is provisional and must be confirmed before the first public release. Review and commit the generated `android/`, `linux/` and `windows/` directories after generation. Do not use `--overwrite` on an established project.

Platform build and packaging is automated in GitHub Actions. Successful workflow runs upload the final package files as per-platform artifacts:

- Android: APK and AAB.
- Windows: Setup EXE and portable ZIP.
- Linux: DEB and portable TAR.GZ.

Pushing a version tag such as `v0.1.0` runs the release pipeline and creates a draft GitHub Release with all platform files attached after every validation and packaging job succeeds. A maintainer reviews and publishes the draft. See [Build and release process](docs/RELEASING.md).

## Security notice

Dayfold is under active development. Encryption, key recovery, database migration, backup and synchronisation have not yet passed their release acceptance tests. Treat current builds as development prototypes.

## Contributing

Read the project specification and architecture documents before changing the storage, vault, cryptography or synchronisation design. Keep changes small, add tests, and report exactly which validation commands were run.
