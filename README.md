<p align="center">
  <img src="docs/assets/icon.png" width="128" height="128" alt="Unplug icon">
</p>

<h1 align="center">Unplug</h1>

<p align="center">
  <strong>Turn external displays off from the menu bar — like pulling the cable, without pulling the cable.</strong>
</p>

<p align="center">
  <a href="https://github.com/iltekin/unplug/releases/latest"><img src="https://img.shields.io/github/v/release/iltekin/unplug?label=release&color=1a73e8" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-1a73e8" alt="macOS 13 or later">
  <img src="https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-universal-1a73e8" alt="Universal binary">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-1a73e8" alt="MIT license"></a>
</p>

<p align="center">
  <a href="https://iltekin.github.io/unplug/">Website</a> ·
  <a href="https://github.com/iltekin/unplug/releases/latest">Download</a> ·
  <a href="#install">Install with Homebrew</a>
</p>

---

Unplug does one thing. It lives in your menu bar and gives every connected external display an on/off switch.

When you switch a display **off**, macOS stops sending it a signal, exactly as if you had pulled the cable: your windows move to the remaining screens and the monitor goes to "No Signal". Switch it back **on** and it returns where it was.

It's useful when you want to focus on one screen, hand a monitor to someone else, watch something on the built-in screen only, or stop a second display from waking up without crawling behind the desk.

## Features

- **One switch per external display.** Real disconnect, not a black overlay or a dimmed screen.
- **Your built-in screen always stays on**, so unplugging a cable can never leave you without a screen.
- **The last active display can't be turned off**, for example with the lid closed.
- **Survives restarts gracefully.** Displays you turned off come back after you log out or restart.
- **Launches at login** and stays out of your way: no Dock icon, no windows.
- **Universal binary** for Apple Silicon and Intel Macs.
- **English and Turkish**, following your system language.
- **Signed and notarized** by Apple, so it opens without Gatekeeper warnings.

## Install

### Homebrew

```bash
brew install --cask iltekin/tap/unplug
```

### Manual

Download `Unplug-x.y.z.zip` from the [latest release](https://github.com/iltekin/unplug/releases/latest), unzip it and move **Unplug.app** to your Applications folder.

Requires macOS 13 Ventura or later.

## Usage

Click the two-displays icon in the menu bar and flip the switch next to a display. That's it.

Displays with the same name get numbered switches. If macOS still lists a monitor after you unplug it, Unplug uses serial numbers to identify the connected displays. When it can't tell which display is still connected, it hides the ambiguous switches and keeps the last verified screen on.

Sleeping displays and displays that mirror another screen stay marked as on. Their switches are locked during sleep or mirroring. Unplug refreshes the menu when the screens wake.

To stop Unplug from launching at login, remove it in **System Settings → General → Login Items**.

## How it works

Unplug uses the private CoreGraphics function `CGSConfigureDisplayEnabled`, the same mechanism other display utilities use to disconnect a display in software. Changes are applied for the current session only, so a restart always brings every display back.

Unplug checks for a usable screen at launch, after a switch changes, when displays change and on wake. It groups notifications that arrive within a second of each other and retries up to twice if the result is unclear. Once the configuration settles with all connected displays on, hardware checks stop.

If a connected display is off or Unplug still can't verify the configuration, it checks again after about a minute. This covers a missed notification when you unplug the last active screen and macOS still lists it as active. A new display or wake event cancels the wait.

Because it relies on a private API, Unplug can't be distributed through the Mac App Store. It's signed with a Developer ID and notarized by Apple instead.

## Build from source

Only the Xcode Command Line Tools are needed (`xcode-select --install`).

```bash
git clone https://github.com/iltekin/unplug.git
cd unplug
./build.sh
open build/Unplug.app
```

Run `./test.sh` to test the menu and display manager with simulated displays. The tests make no changes to your monitors.

The app icon is generated from code. To regenerate it after a change:

```bash
swift scripts/make-icon.swift Resources/AppIcon.icns
```

## Releasing

See **[RELEASING.md](RELEASING.md)** for the one-time setup and the full checklist: build, sign, notarize, publish the GitHub release, update the Homebrew cask and verify. In short:

```bash
./release.sh 1.0.1
gh release create v1.0.1 build/Unplug-1.0.1.zip --title "Unplug 1.0.1" --notes "..."
cp packaging/unplug.rb ~/Developer/homebrew-tap/Casks/unplug.rb   # then commit and push the tap
```

## License

[MIT](LICENSE) © 2026 Sezer Iltekin
