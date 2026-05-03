# SpaceMover

Background agent that moves the focused window to the previous or next
macOS Space via a global hotkey.

| Shortcut | Action |
|---|---|
| `Ctrl + Shift + Option + Cmd + ←` | Move window to previous Space |
| `Ctrl + Shift + Option + Cmd + →` | Move window to next Space |

When there is no adjacent Space, the window stays put.

Requires macOS 11.5+ (tested on Sequoia 15.x), at least 2 Spaces, and
the system shortcut "Move left/right a space" enabled (default).

---

## Install

1. Unzip `release/SpaceMover-1.0.zip`.
2. Double-click **`Install.command`**. It copies the app to
   `/Applications/SpaceMover.app`, registers a LaunchAgent, and starts
   the agent.
3. Open **System Settings → Privacy & Security → Accessibility**, add
   `/Applications/SpaceMover.app` (`+` button), and toggle it ON.

The hotkey is live within 3 seconds. The agent starts on every login.

Verify with `tail -f /tmp/spacemover.log` — you should see
`Hotkey listener active.`.

---

## Build from source

```bash
xcodebuild -project SpaceMover.xcodeproj -scheme SpaceMover \
           -configuration Release ARCHS="arm64 x86_64" \
           ONLY_ACTIVE_ARCH=NO SYMROOT=$(pwd)/build
```

Or with `swiftc`:

```bash
swiftc -O -o SpaceMover SpaceMover/main.swift \
  -framework AppKit -framework ApplicationServices -framework CoreGraphics
```

To replace the running install with a rebuild:

```bash
sudo cp -f build/Release/SpaceMover \
        /Applications/SpaceMover.app/Contents/MacOS/SpaceMover
sudo codesign --force --sign - --deep /Applications/SpaceMover.app
sudo killall tccd
launchctl kickstart -k gui/$(id -u)/com.user.spacemover
```

If TCC rejects the new cdhash, remove and re-add `SpaceMover.app` in
the Accessibility panel.

---

## How it works

macOS exposes no public API to move windows between Spaces. SpaceMover
captures the hotkey via `CGEventTap`, finds the focused window through
the Accessibility API, then synthesizes a title-bar grab + the system
`Ctrl + ←/→` shortcut. The grabbed window follows the Space transition.
After release, the original window position is restored via AX so failed
switches leave no drift.

Pure Swift, no third-party dependencies.

---

## Uninstall

```bash
launchctl unload -w ~/Library/LaunchAgents/com.user.spacemover.plist
rm ~/Library/LaunchAgents/com.user.spacemover.plist
sudo rm -rf /Applications/SpaceMover.app
rm -f /tmp/spacemover.log
```

Then remove the `SpaceMover` entry from *Privacy & Security →
Accessibility*.

---

## Troubleshooting

- **Log stuck on `Still waiting for Accessibility permission` even
  though the toggle is ON.** TCC's stored cdhash is stale after a
  rebuild. Run `sudo killall tccd && launchctl kickstart -k
  gui/$(id -u)/com.user.spacemover`. If it persists, remove and re-add
  the app in System Settings.
- **Hotkey fires but the window does not switch Spaces.** Confirm
  Mission Control's `Ctrl + ←/→` is enabled, you have ≥2 Spaces, and
  the window is not fullscreen.
- **`AXFocusedWindow on <App> failed`.** Frontmost app does not expose
  its focused window over AX. Switch to a standard app and retry.

---

## Files

- [SpaceMover/main.swift](SpaceMover/main.swift) — full implementation.
- [SpaceMover.xcodeproj](SpaceMover.xcodeproj/) — Xcode project.
- [release/SpaceMover-1.0.zip](release/SpaceMover-1.0.zip) — universal
  ad-hoc-signed bundle + `Install.command` ready to distribute.
