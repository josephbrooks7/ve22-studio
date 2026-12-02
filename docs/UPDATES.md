# VE-22 Studio — Software updates

VE-22 Studio is an experimental native macOS controller/editor. Its verified USB/MIDI functionality currently consists of opening the VE-22 CoreMIDI endpoints and receiving the universal device identity reply. Reading actual hardware presets and changing device parameters are **not yet implemented or verified**.

## Release process

1. Build and test on a Mac using macOS 12 or later, including Intel compatibility.
2. Package a signed/notarized application archive where possible.
3. Publish a tagged GitHub release with release notes, the downloadable archive, and its SHA-256 checksum.
4. Publish a versioned update manifest that refers to the GitHub release asset; never point users to a mutable branch ZIP.
5. Have the app check for a newer version, verify expected download origin and SHA-256, request confirmation, then safely replace the app with a previous-version backup. Do not remove user-created presets or discovery history.
6. Document an explicit rollback path.

### Update manifest proposal

```json
{
  "version": "0.4.0",
  "url": "https://github.com/josephbrooks7/ve22-studio/releases/download/v0.4.0/VE22-Studio-v0.4.0.zip",
  "sha256": "REPLACE_WITH_REAL_ARCHIVE_SHA256",
  "notes": "Release notes"
}
```

The example is **not** a published release or active feed.

## Private repository caveat

For a **private** GitHub repository, the normal GitHub release asset URL and raw-content URLs may require authentication. Do not embed a personal access token in the app. Use an authenticated GitHub flow, a private distribution endpoint with expiring links, or explicit authenticated downloads. Until that exists, the update checker must report that updates are not configured rather than claim automatic installation.

## Data safety

Never commit local files under `~/Documents/VE22 Studio/`, diagnostic logs, user preset exports, signing certificates, tokens, credentials, or captured private USB data.
