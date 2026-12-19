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

Unplug lists your connected external displays in the menu bar. A checkmark means a display is on.

When you switch a display **off**, macOS stops sending it a signal, exactly as if you had pulled the cable: your windows move to the remaining screens and the monitor goes to "No Signal". Switch it back **on** and it returns where it was.

It's useful when you want to focus on one screen, hand a monitor to someone else, watch something on the built-in screen only, or stop a second display from waking up without crawling behind the desk.

## Features

- **One menu item per external display.** Choose a display with the mouse, keyboard or VoiceOver.
- **Your built-in screen always stays on**, so unplugging a cable can never leave you without a screen.
- **The last active display can't be turned off**, for example with the lid closed.
- **Survives restarts gracefully.** Displays you turned off come back after you log out or restart.
- **Optional Launch at Login.** Unplug lives in the menu bar without a Dock icon.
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

Open the two-displays menu and choose a display to turn it off or on. With the menu open, use the arrow keys to select a display and press Return. With VoiceOver, use VO-Space to activate the item.

If a menu item is dimmed, the text below its name explains why. For example, the last active display has to stay on.

If a change fails or Unplug can't confirm it, Unplug explains what to try next. Reopen the menu to check the current display state. If Unplug can't read the display list, it shows a message and retries. Background checks never open alerts on their own.

Displays with the same name are numbered. If macOS still lists a monitor after you unplug it, Unplug uses serial numbers to identify the connected displays. When it can't tell which display is still connected, it hides the ambiguous entries and keeps the last verified screen on.

Sleeping displays and displays that mirror another screen stay marked as on. Their menu items are disabled during sleep or mirroring. Unplug refreshes the menu when the screens wake.

Choose **Launch at Login** in the Unplug menu to turn automatic startup on or off. A checkmark means it’s on. If the menu says **Approval Required**, choose that item, then **Open Login Items** to allow Unplug in System Settings.

You can also change this setting in **System Settings → General → Login Items**. Unplug checks it each time you open the menu. If you turn it off, it stays off when you reopen Unplug.

## How it works

Unplug uses two private CoreGraphics functions. `CGSGetDisplayList` finds displays even after they disappear from the list of online screens. `CGSConfigureDisplayEnabled` disconnects and reconnects them for the current login session only.

Apple can change or remove these functions in a macOS update. Unplug checks for both at launch. If either is missing, the menu explains why display controls are unavailable. About, Launch at Login and Quit still work. Automatic recovery also needs both functions. If a display was already off, log out and back in or restart to end the session.

Unplug checks for a usable screen at launch, after you turn a display on or off, when displays change and on wake. It groups notifications that arrive within a second of each other and retries up to twice if the result is unclear. Once the configuration settles with all connected displays on, hardware checks stop.

If a connected display is off or Unplug still can't verify the configuration, it checks again after about a minute. This covers a missed notification when you unplug the last active screen and macOS still lists it as active. A new display or wake event cancels the wait.

Because it relies on private APIs, Unplug can't be distributed through the Mac App Store. It's signed with a Developer ID and notarized by Apple instead.

## Build from source

Use the Xcode Command Line Tools with Swift 6 (`xcode-select --install`).

```bash
git clone https://github.com/iltekin/unplug.git
cd unplug
./build.sh
open build/Unplug.app
```

The build checks both architectures for direct imports of the private functions.

The app icon is generated from code. To regenerate it after a change:

```bash
swift scripts/make-icon.swift Resources/AppIcon.icns
```

## Automated checks

Run the display safety tests on macOS with Swift 6, even without a signed-in graphical session.

```bash
./test.sh --core
```

The tests feed simulated snapshots to the display manager and record its configuration requests. They never start the app, query or change real displays, or register login items. They cover the last-screen guard, stale selections, identical monitors, closed-lid recovery with logging enabled and disabled, sleep and wake, mirroring, failed queries and successful switching.

On pull requests and pushes to `main`, [GitHub Actions](.github/workflows/ci.yml) runs the same command and builds with `SIGN_IDENTITY=- ./build.sh`. It verifies the arm64 and x86_64 slices and the ad hoc signature, then lints the bundled `Info.plist` and both English and Turkish translations. No release credentials are needed.

In a graphical session, run `./test.sh` for the full suite. It also checks both architectures in Swift 6 mode with warnings treated as errors and tests the English and Turkish menus, including missing private functions, failed display changes and retries. The tests leave your monitors and login preferences unchanged.

## Physical monitor checks

These checks use the running app and real displays. Keep the laptop lid open or another usable screen available while testing cable changes.

- Switch an external monitor off and on. Check that the signal, window placement and menu checkmark follow the change. The built-in display should never appear as a switch.
- Unplug and replug each external monitor in turn. Check that the menu drops stale entries and restores the correct controls. With two identical monitors, verify which screen each numbered item controls.
- With the Mac running in closed-lid mode and one external screen active, check that its menu item is disabled. Reopen the lid and confirm switching is available once the built-in panel is usable.
- Put the displays to sleep and wake them. Check that the menu refreshes and a previously disabled monitor stays off while another screen is usable.
- Mirror two screens. Check that the mirror stays marked on and cannot be switched off independently. Stop mirroring and verify the controls refresh.

## Releasing

See **[RELEASING.md](RELEASING.md)** for the one-time setup and the full checklist: build, sign, notarize, publish the GitHub release, update the Homebrew cask and verify. In short:

```bash
./release.sh 1.0.1
gh release create v1.0.1 build/Unplug-1.0.1.zip --title "Unplug 1.0.1" --notes "..."
cp packaging/unplug.rb ~/Developer/homebrew-tap/Casks/unplug.rb   # then commit and push the tap
```

## License

[MIT](LICENSE) © 2026 Sezer Iltekin
