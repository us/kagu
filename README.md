# Kagu

One record button for your Mac. Kagu records your microphone and everything the Mac plays (Meet, Discord, a video) into one file, and can write a transcript on this Mac with **You** and **Them** kept apart, with a short summary on macOS 26. It notices when a call starts and asks whether to record it. No account, no cloud; what you hear does not change.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshot-dark.png">
  <img src="docs/screenshot-light.png" alt="Kagu library with a transcribed recording">
</picture>

## Install

```sh
curl -fL -o /tmp/Kagu.dmg https://github.com/us/kagu/releases/latest/download/Kagu.dmg && hdiutil attach -nobrowse -quiet /tmp/Kagu.dmg && ditto /Volumes/Kagu/Kagu.app /Applications/Kagu.app && hdiutil detach -quiet /Volumes/Kagu && open /Applications/Kagu.app
```

Or download [Kagu.dmg](https://github.com/us/kagu/releases/latest/download/Kagu.dmg) and drag Kagu to Applications before the first open, so updates can replace it. Kagu is signed but not notarized, so macOS may block that first open: then press Open Anyway in System Settings, Privacy & Security.

Needs an Apple silicon Mac with macOS 15 or newer. Summaries need macOS 26 with Apple Intelligence.

Build from source: `IDENTITY="<your signing identity>" ./build.sh`. Everything else: [docs/leaflet.md](docs/leaflet.md).

## Updates

While it runs, Kagu checks for a new version every 6 hours, downloads it in the background and installs it once nothing is recording, transcribing, importing or downloading, no call is on and Kagu is not the app in front; quitting installs it too. Kagu > Check for Updates... checks now. Settings > General > Updates turns automatic installs off.

## Checks

Checks run locally, on a Mac. Once per clone: `git config core.hooksPath .githooks`, so that a commit touching the app builds it and runs the selftest. Before a merge or a release: `scripts/check.sh`.

A commit made on Linux skips the Swift part, and the hook says so. The maintainer then runs `scripts/check.sh` on a Mac before the merge.

## Releases

Versions come from Conventional Commits, through release-please run by hand. On `main`, this opens or updates the release PR:

```sh
gh auth token | tr -d '\n' | bunx release-please@17.13.1 release-pr --repo-url=us/kagu --token=/dev/stdin
```

After that PR is merged, this tags `vX.Y.Z` and publishes the GitHub Release:

```sh
gh auth token | tr -d '\n' | bunx release-please@17.13.1 github-release --repo-url=us/kagu --token=/dev/stdin
```

Then, on the Mac that holds the signing certificate and the update key (`~/.config/kagu/sparkle_private_key`):

```sh
git checkout vX.Y.Z && scripts/release.sh X.Y.Z
```

It builds and signs Kagu, and uploads `Kagu-X.Y.Z.zip`, `Kagu.dmg` and `appcast.xml` to the release. Installed copies pick it up from `releases/latest/download/appcast.xml`.

## For agents

[skills/kagu/SKILL.md](skills/kagu/SKILL.md) tells a coding agent where recordings and transcripts are and how to make one.
