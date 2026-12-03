# VE-22 Studio updates

In VE-22 Studio 0.3.2 or later, choose Updates, Check for updates, and Download and Install. The app downloads the prebuilt macOS bundle, verifies its SHA-256 against the GitHub release manifest, swaps the bundles on the same volume, and restarts. It keeps the previous bundle alongside the installed app. Local presets and discovery history remain in ~/Documents/VE22 Studio/.

For the one-time move from an older version, download the source installer ZIP and run Build and Launch.command. This installs into ~/Applications. The separate prebuilt app archive is ad hoc signed and serves the in-app updater.

To roll back, quit VE-22 Studio. Move the current app out of its installed location, then rename the previous app to VE22 Studio.app and open it from that location.

The GitHub release job compiles the app for Intel and Apple silicon with a macOS 12 deployment target. It publishes the existing source installer ZIP, the prebuilt app ZIP, and a manifest with URLs and SHA-256 hashes for both archives. The release manifest and assets are public.

## Disk images

Each release also has a disk image, `VE22-Studio-<version>.dmg`. Open it and drag VE22 Studio to Applications.

Every push to a `claude/*` branch publishes a preview disk image as a pre-release named `preview-<branch>`, for example `preview-claude-audio`. Preview releases are never marked latest, so the in-app updater doesn't offer them.

The app is ad hoc signed, not notarized. The first time you open it, macOS may block it. If so, right-click the app and choose Open, or go to System Settings → Privacy & Security and choose Open Anyway.
