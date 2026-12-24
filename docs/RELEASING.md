# Releasing DiskPulse

DiskPulse uses a single curated [CHANGELOG.md](../CHANGELOG.md) as the source of truth for release history and GitHub Release notes, enforced by `scripts/changelog.sh`, `scripts/check.sh`, and `scripts/release.sh`.

> **Rule:** Every version release **must** update `CHANGELOG.md` with a finalized, non-empty, dated `## [X.Y.Z] — YYYY-MM-DD` section (with no `## [Unreleased]` heading remaining) and bump `Resources/Info.plist` before tagging or running `./scripts/release.sh`.

## Release Checklist

### 1. Draft the changelog from commits since the last tag

```bash
./scripts/changelog.sh draft 0.4.0 > /tmp/dp-notes.md
```

Review and polish `/tmp/dp-notes.md` into clear, user-facing prose (group highlights first under `### Added`, `### Changed`, `### Fixed`, or `### Security`; drop internal-only noise).

### 2. Update `CHANGELOG.md` and bump `Resources/Info.plist`

```bash
./scripts/changelog.sh release 0.4.0 --notes-file /tmp/dp-notes.md
rm -f /tmp/dp-notes.md
```

What this does:
- Prepends `## [0.4.0] — YYYY-MM-DD` to `CHANGELOG.md` (or promotes an existing `## [Unreleased]` section if `--notes-file` is omitted).
- Validates `CHANGELOG.md` strictly against `0.4.0` (non-empty section, valid non-future date, no `Unreleased` heading, topmost release matches `0.4.0`).
- Sets `CFBundleShortVersionString` to `0.4.0` and increments `CFBundleVersion` in `Resources/Info.plist`.

*(Alternatively, if you prefer to edit `CHANGELOG.md` by hand, verify it with `./scripts/changelog.sh check --version 0.4.0` and update `Resources/Info.plist` to match.)*

### 3. Run full release gates and commit the release prep

```bash
./scripts/check.sh --release
git add CHANGELOG.md Resources/Info.plist
git commit -m "build(release): prepare v0.4.0"
```

### 4. Rehearse with `--dry-run` (optional)

```bash
./scripts/release.sh 0.4.0 --dry-run
```

This validates `Info.plist`, `CHANGELOG.md`, clean working tree, and gates, and prints the exact GitHub Release notes preview without signing, notarizing, or writing artifacts.

### 5. Build, sign, notarize, and package

```bash
./scripts/release.sh 0.4.0
```

`scripts/release.sh` will refuse to run if `CHANGELOG.md` is missing a finalized `0.4.0` section or still contains `## [Unreleased]`. On success, it outputs:
- `dist/release/DiskPulse-0.4.0-arm64.dmg`
- `dist/release/DiskPulse-0.4.0-arm64.zip`
- `dist/release/SHA256SUMS.txt`
- `dist/release/RELEASE_NOTES.md` (extracted from `CHANGELOG.md` + SHA-256 checksums)

### 6. Tag and publish the GitHub Release

```bash
git tag -a v0.4.0 -m "Release v0.4.0"
git push origin main v0.4.0
gh release create v0.4.0 \
  dist/release/DiskPulse-0.4.0-arm64.dmg \
  dist/release/DiskPulse-0.4.0-arm64.zip \
  dist/release/SHA256SUMS.txt \
  --title "DiskPulse v0.4.0" \
  --notes-file dist/release/RELEASE_NOTES.md
```

### 7. Verify the Homebrew cask update

Publishing the GitHub Release automatically triggers [`.github/workflows/homebrew-cask.yml`](../.github/workflows/homebrew-cask.yml), which:

1. Reads the `DiskPulse-<version>-arm64.dmg` SHA-256 from the release's `SHA256SUMS.txt`.
2. Updates `Casks/diskpulse.rb` in `ngutman/homebrew-tap` using the `HOMEBREW_TAP_DEPLOY_KEY` deploy key secret.
3. Runs `./scripts/verify-cask.sh <version> --brew --install` on `macos-15` to audit, install, and verify the installed app's `CFBundleShortVersionString`.

The workflow also runs weekly on a schedule to catch any drift between the latest GitHub Release and the tap. To verify locally at any time:

```bash
./scripts/verify-cask.sh 0.4.0 --brew
```

## Changelog Conventions

- Format follows Keep a Changelog: `## [X.Y.Z] — YYYY-MM-DD` with `### Added`, `### Changed`, `### Fixed`, `### Removed`, `### Security` subsections.
- Keep entries user-facing and concise; include PR references `(#N)` when helpful.
- Never include personal paths, usernames, or secrets (`scripts/check.sh` scans `CHANGELOG.md` and `docs/`).
- `./scripts/changelog.sh check` runs automatically in `./scripts/check.sh` (including `.githooks/pre-commit` and GitHub Actions CI).
