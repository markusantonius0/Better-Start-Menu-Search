# CmdPal Start Search

**Replace Windows Start Menu search with [PowerToys Command Palette](https://learn.microsoft.com/windows/powertoys/command-palette/overview)** — seamlessly, with zero system modifications.

![Windows 11](https://img.shields.io/badge/Windows%2011-0078D4?logo=windows11&logoColor=white)
![PowerToys](https://img.shields.io/badge/PowerToys-Required-blue)
![AutoHotkey v2](https://img.shields.io/badge/AutoHotkey-v2-green)
![License](https://img.shields.io/badge/License-MIT-yellow)

## What It Does

Press the **Windows key** to open the Start Menu like normal. The moment you **start typing**, the Start Menu dismisses and **PowerToys Command Palette** takes over with your query already entered — no lost keystrokes.

| Action | Result |
|---|---|
| `Win` → click pinned apps | Normal Start Menu behavior (unchanged) |
| `Win` → type `calc` | Start Menu closes → Command Palette opens with `calc` |
| `Win + S` or `Win + Q` | Command Palette opens directly |
| `Win` → `Ctrl + V` | Command Palette opens with clipboard contents |

> **Zero registry edits. Zero system file patches.** Just a lightweight background script that can be stopped at any time to instantly restore default Windows behavior.

## Quick Start

### Option A: Download the installer (recommended)

1. Open the [latest release](https://github.com/markusantonius0/Better-Start-Menu-Search/releases/latest).
2. Under **Assets**, download `BetterStartMenuSearch-Setup-<version>.exe`.
3. Run it. No administrator rights are needed.

The installer isn't code-signed, so Windows may show "Windows protected your PC". If it does, choose **More info** > **Run anyway**.

### Option B: PowerShell

This needs [Git](https://git-scm.com/install/windows).

```powershell
# Clone the repo
git clone https://github.com/markusantonius0/Better-Start-Menu-Search.git
cd Better-Start-Menu-Search

# Run setup (installs prerequisites if needed)
powershell -ExecutionPolicy Bypass -File Setup.ps1
```

**Keep the folder afterwards.** The script runs from it, so put it somewhere permanent before running setup. If you move it later, run setup again from the new location.

Instead of the last command, you can double-click **`Setup.bat`** in the folder.

### WinGet (not available yet)

The package has been submitted to the WinGet community repository and is waiting for approval. **This command doesn't work until it is approved:**

```powershell
winget install --id MarkusAntonius0.BetterStartMenuSearch --exact
```

### What setup does

Every option runs the same setup, which will:

1. ✅ Check for **winget** (Windows Package Manager)
2. ✅ Install **PowerToys** if missing (via winget)
3. ✅ Enable **Command Palette** in PowerToys settings
4. ✅ Disable legacy **PowerToys Run** (avoids hotkey conflicts)
5. ✅ Install **AutoHotkey v2** if missing (via winget)
6. ✅ Detect your Command Palette hotkey and save it to `settings.ini`
7. ✅ Register a **startup shortcut** so it runs on every login
8. ✅ Launch immediately

## Uninstall

**If you used the installer:** open Windows **Settings** > **Apps** > **Installed apps** (**Apps & features** on Windows 10) and uninstall **CmdPal Start Search**. This stops the script and removes its startup shortcut and installed files.

**If you used PowerShell or `Setup.bat`:** double-click **`Uninstall.bat`** in the folder you kept, or run this from that folder:

```powershell
powershell -ExecutionPolicy Bypass -File Uninstall.ps1
```

This stops the background script and removes the startup shortcut. You can then delete the folder, or run `Setup.ps1` again to re-enable it.

PowerToys and AutoHotkey are **not** uninstalled either way.

## Building a release installer

The Inno Setup installer installs per-user under `%LOCALAPPDATA%\Programs\CmdPalStartSearch`, then runs `Setup.ps1` to configure and launch the integration. It supports Inno Setup's silent switches used by WinGet (`/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-`). Uninstalling runs `Uninstall.ps1` before removing the installed files. The existing manual setup and uninstall scripts remain available.

To publish a versioned installer, merge the installer changes and push a `vMAJOR.MINOR.PATCH` tag (for example, `v1.0.0`). The release workflow builds and attaches `BetterStartMenuSearch-Setup-MAJOR.MINOR.PATCH.exe` to the GitHub release. For example, the download URL for `v1.0.2` is:

`https://github.com/markusantonius0/Better-Start-Menu-Search/releases/download/v1.0.2/BetterStartMenuSearch-Setup-1.0.2.exe`

To submit to WinGet after publishing a release (for example `v1.0.2`):

```powershell
.\winget\New-WingetManifests.ps1 -Version 1.0.2      # downloads the asset, hashes it, writes manifests
winget validate --manifest .\winget\manifests\m\MarkusAntonius0\BetterStartMenuSearch\1.0.2
winget install  --manifest .\winget\manifests\m\MarkusAntonius0\BetterStartMenuSearch\1.0.2   # optional local test
```

Testing with `winget install --manifest` first needs `winget settings --enable LocalManifestFiles`, run once as administrator.

Copy that `manifests\m\MarkusAntonius0\BetterStartMenuSearch\1.0.2` folder to the same path in your fork of `microsoft/winget-pkgs` and open a pull request. The generated manifests include the schema headers winget-pkgs requires, declare PowerToys and AutoHotkey as dependencies, and set the installer's ProductCode. CI builds the installer, validates these manifests, and runs a full silent install → Start Menu typing test → uninstall on every push.

## How It Works

A lightweight [AutoHotkey v2](https://www.autohotkey.com/) script runs in the background (~3 MB RAM) and watches for keyboard input while the Windows Start Menu or Search Host has focus:

```
User presses Win          → Start Menu opens normally
                          → AHK starts listening for typed characters (other keys still go to Start)
User types a character    → AHK keeps it, and every character after it, away from Start
                          → Sends Escape to dismiss Start Menu
                          → Sends your CmdPal hotkey (read from Command Palette's settings)
                          → Types everything you typed into CmdPal's search box, in order
```

Characters are produced with your own keyboard layout, so AltGr symbols, accents, dead keys and CapsLock come out as you typed them. Everything is collected by one listener inside the keyboard hook from the moment Start opens, so fast typing is never lost or reordered, even while Command Palette is still opening.

The script only activates while Start or Windows Search has focus (`StartMenuExperienceHost.exe`, `SearchHost.exe`, or `SearchApp.exe` on Windows 10) **and** Command Palette is running. If PowerToys is closed, Start and Windows Search work exactly as normal. All other applications and keyboard shortcuts (`Win+E`, `Win+L`, `Alt+Tab`, etc.) are unaffected.

**Closing it with Start:** while Command Palette is open, clicking the Start button or pressing the Windows key closes it, as it would close Windows Search, and Start doesn't open. Shortcuts such as `Win+E` still work. The script looks at mouse clicks and the Windows key only while Command Palette is open.

## System Tray

Look for the green **H** icon in your Windows taskbar system tray:

| Menu Item | Description |
|---|---|
| **Suspend / Resume** | Temporarily disable the interceptor without closing it |
| **Reload Script** | Apply changes made to the `.ahk` file |
| **Exit** | Close the script completely |

## Requirements

- **Windows 11 or Windows 10**, x64 or ARM64
- **[Microsoft PowerToys](https://github.com/microsoft/PowerToys)** with Command Palette enabled
- **[AutoHotkey v2](https://www.autohotkey.com/)** (v2.0+)

All prerequisites are installed automatically by `Setup.ps1` via [winget](https://learn.microsoft.com/windows/package-manager/winget/), for the current user only (no administrator rights needed). Without winget, install PowerToys and AutoHotkey yourself first; setup then uses them.

## Compatibility

Every change is tested automatically on clean Windows machines ([`compat.yml`](.github/workflows/compat.yml)): install, real typing in the Start menu, reinstall, and uninstall.

| Tested situation | Result |
|---|---|
| Windows 11 (Windows Server 2025 shell), x64 | ✅ |
| Windows 10 (Windows Server 2022 shell, build 20348), x64 | ✅ |
| Windows 11 on ARM64 | ✅ |
| US, German (QWERTZ) and French (AZERTY) keyboards, including AltGr characters, dead keys and CapsLock | ✅ |
| Fast typing, Backspace during the switch to Command Palette | ✅ nothing lost or reordered |
| PowerToys and AutoHotkey already installed (for all users), Command Palette turned off | ✅ setup turns it on |
| Custom Command Palette hotkey | ✅ picked up automatically |
| Manual install from a folder with spaces and accented characters | ✅ |
| Upgrade from v1.0.0 and v1.0.1 | ✅ |
| PowerToys not running | ✅ Start and Windows Search work as normal |
| No winget | ✅ setup explains what to install, and the installer reports it |

Not covered by the automated tests:

- **Input methods (IMEs)** for Chinese, Japanese, or Korean.
- **Standard (non-administrator) accounts.** Setup installs everything per-user, so it should not need administrator rights, but the test machines run as administrator.

## Files

| File | Purpose |
|---|---|
| `PowerToys_StartSearch.ahk` | The core background interceptor script |
| `Setup.bat` | Double-click launcher for `Setup.ps1` |
| `Setup.ps1` | One-click installer (prerequisites + startup + launch) |
| `Uninstall.bat` | Double-click launcher for `Uninstall.ps1` |
| `Uninstall.ps1` | Stops the script and removes the startup shortcut |
| `settings.ini` | Created by `Setup.ps1`: your Command Palette hotkey (not committed) |
| `installer/CmdPalStartSearch.iss` | Per-user Inno Setup package definition for WinGet |
| `LICENSE` | MIT License |
| `.gitignore` | Ignores temporary and local workspace files |
| `.github/workflows/validate.yml` | CI: syntax checks, AHK runtime tests, and a silent install/uninstall end-to-end test |
| `.github/workflows/compat.yml` | CI: compatibility matrix (Windows versions, ARM64, keyboard layouts, upgrades, and more) |
| `tests/` | AutoHotkey test scripts and `compat/Invoke-Scenario.ps1`, run by CI |
| `.github/workflows/release.yml` | Builds and attaches versioned installers to tagged GitHub releases |

## FAQ

**Q: Does this modify Windows system files or the registry?**
No. It's a user-space script that intercepts keystrokes only when the Start Menu has focus. Stopping the script instantly restores default behavior.

**Q: Will this conflict with other AutoHotkey scripts?**
No. The hotkeys are context-sensitive — they only activate when the Start Menu or Windows Search is the active window.

**Q: What if I change my Command Palette hotkey?**
Nothing to do. The script reads the hotkey from Command Palette's own settings and picks up changes within a couple of seconds.

**Q: Does it work with non-US keyboards?**
Yes. Keys are converted with your own keyboard layout, so German, French, and other layouts (including AltGr characters like `@` or `€`) type exactly what you pressed.

**Q: I typed in Start but Windows Search kept the text.**
Command Palette isn't running (PowerToys is closed or Command Palette is turned off), so the script stays out of the way. Start PowerToys and make sure Command Palette is enabled in PowerToys Settings. If Command Palette is running but doesn't open, the script shows a notification and gives your text to Windows Search, so nothing is lost.

**Q: PowerToys runs as administrator. Does this still work?**
Not while this script runs as a normal user: Windows doesn't let a normal program type into, or bring forward, a program running as administrator. The script notices, shows a notification, and leaves Start alone. Turn off **Always run as administrator** in PowerToys Settings > General, or run the script as administrator too.

**Q: Command Palette opened but I couldn't type in it.**
Windows sometimes keeps a newly opened window behind the one you were using. The script brings Command Palette to the front; if that fails, it closes Command Palette again and gives your text to Windows Search, so nothing gets stuck on screen. If you see this, update to the latest version. To close a stuck Command Palette yourself, click in it and press `Esc`, or press its hotkey (`Win`+`Alt`+`Space` by default).

**Q: Setup said it did not finish.**
The details are in `%TEMP%\CmdPalStartSearch-Setup.log`. The most common causes are no internet connection or no `winget`; in that case, install [PowerToys](https://aka.ms/installpowertoys) and [AutoHotkey v2](https://www.autohotkey.com/) yourself, then run **Configure CmdPal Start Search** from the Start menu (or `Setup.bat`).

**Q: Does it work with the Win key held for other shortcuts?**
Yes. Only single keypresses while the Start Menu is open are intercepted. Holding `Win` and pressing `E`, `D`, `L`, etc. works exactly as before.

## License

[MIT](LICENSE)
