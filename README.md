# GOS 5D Controller

A menu-bar app (no Dock icon) that switches d&b amplifiers on when this Mac sends audio to a chosen output device, and to standby once it has been quiet for a set time. Its look follows GOS SFX Library Server: Dark/Light palette, GOS logo, amber-ruled header.

## How it works

- **Listening.** A Core Audio process tap (macOS 14.2+) on the chosen output device, by default the RME Digiface Dante. It measures the peak level of everything any app plays to that device, after mixing, and changes nothing you hear. macOS asks once for *System Audio Recording* permission. Audio arriving at the amps from elsewhere on the Dante network isn't seen.
- **Switching.** When audio rises above the threshold (default −60 dBFS), every amplifier set to *Switch with the audio* is powered on. After the audio has stayed below the threshold for the standby time (default 15 min), those amplifiers go to standby. An amplifier that was offline at the moment of switching catches up when it reconnects. *All On* / *All to Standby* and the per-amp buttons work by hand at any time.
- **Amplifier control.** d&b's OCA (AES70) protocol, OCP.1 over TCP, implemented in `Sources/App/OCAClient.swift`. The app walks the amplifier's object tree to find the power switch by role path and sets its position (1 = on, 0 = standby). Values come from d&b's Bitfocus Companion module:

| Model | Port | Power switch role path |
|---|---|---|
| 5D | 50014 | `Settings_Box/Settings_PwrOn` |
| 40D / D40 | 50014 | `Settings/Settings_PwrOn` |
| D80 / D20 / 30D / 10D | 30013 | `Settings/Settings_PwrOn` |

The 5D needs firmware 5.0.1 or later for OCA control (d&b TI 321).

## Build

```bash
scripts/build.sh
```

This produces `dist/GOS 5D Controller.app` and `dist/ocaprobe`. Build products go to `~/Library/Caches/GOS5DController-build`. The app is signed with your Developer ID certificate if the keychain has one, so macOS keeps its permissions across rebuilds.

## Checking an amplifier from Terminal

```bash
dist/ocaprobe 192.168.1.236 --roots
```

That command is read-only: it prints the name, model and firmware, the root objects, and the power switch position. `--set 1` switches the amp on and `--set 0` puts it in standby. Use `--port` and `--path` for other models.

## Files

- `Sources/App/App.swift`: the menu bar and app delegate
- `Sources/App/Controller.swift`: settings, signal detection, switching logic, event log (`~/Library/Logs/GOS 5D Controller.log`)
- `Sources/App/AudioMonitor.swift`: output-device list and the process tap
- `Sources/App/Amplifier.swift`: amplifier models and the per-amp OCA connection (polls power every 3 s)
- `Sources/App/OCAClient.swift`: OCP.1 client
- `Sources/App/SettingsView.swift`, `Theme.swift`: the window, styled like GOS SFX Library
