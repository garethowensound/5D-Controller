# GOS 5D Controller: handover

Last updated 27 Nov 2026 (version 0.1.0). Repository: `garethowensound/5D-Controller` on GitHub.

## What it is

A macOS menu-bar app (no Dock icon) for Gareth's office. It powers d&b amplifiers up when this Mac sends audio to a chosen output device and puts them in standby once that output has been quiet for a set time. It can drive any number of amplifiers. The look follows GOS SFX Library Server: CableTron Dark/Light palette, GOS logo, amber-ruled header.

- **Office amplifier:** d&b 5D "OFFICE C S SL S", firmware V5.2.0, at 192.168.1.236.
- **Audio interfaces on this Mac:** RME Digiface Dante, UID `RMEUSBDevice-161-24218093`, and Dante USB I/O Module, UID `AppleUSBAudioEngine:Audinate:Dante USB I/O Module:21320000:1,2`. The Dante USB I/O Module is the Mac's default output.
- **Settings as of handover:** watching the **Dante USB I/O Module**, with a 5 min standby time. Gareth changed both in the app.

## Status

Working and tested against the real 5D on 27 Nov 2026:

| Test | Result |
|---|---|
| Read-only OCA probe | Connects on TCP 50014 and reads the model, name and firmware. Finds `Settings_Box/Settings_PwrOn` = object `0x10000101`. |
| Standby over OCA | Position went from 1 to 0, and the app showed "now in standby" within 3 s |
| Detection + switch on | A 3 s, 1 kHz, −30 dBFS tone sent to the Digiface was detected at −30 dBFS, and the app sent power on in the same second. The amp read position 1 afterwards. |
| Permissions | Local Network and System Audio Recording granted to the Developer-ID-signed app |

Not yet seen running: **automatic standby after the quiet period**. It uses the same switching path that was tested, but nobody has waited it out. Check the Activity tab for "No audio for N min: switching to standby".

## Using it

- **Menu bar icon:** d&b-style mark of three squares with a circle bottom left. Filled when an amp is on, outlined when all are in standby, faint when an amp can't be reached or the audio monitor has a problem.
- **Menu:** status, a standby countdown, each amp (click to switch it), All On / All to Standby, Switch Automatically, Settings…, Quit.
- **Settings, Status tab:** level meter with the threshold marked, each amp's state and On/Standby buttons, All On / All to Standby, automatic toggle.
- **Settings, Amplifiers tab:** add or remove amps. Each has a name, IP, model (5D, 40D/D40, or D80/D20/30D/10D) and a "Switch with the audio" toggle; amps with it off are only switched by hand. Name and IP are saved on Return or when the field loses focus.
- **Settings, Audio tab:** output device to watch, threshold (−90…−20 dBFS, default −60), standby delay (1–240 min, default 15), automatic toggle, Open at login, Dark/Light appearance.
- **Settings, Activity tab:** event log, also written to `~/Library/Logs/GOS 5D Controller.log`.
- Settings are stored in UserDefaults domain `com.garethowensound.5dcontroller`: `amplifiers` (JSON), `monitoredDeviceUID`, `thresholdDB`, `standbyMinutes`, `automatic`, `uiStyle`.

## Build and run

```bash
scripts/build.sh            # release
scripts/build.sh debug
open "dist/GOS 5D Controller.app"
```

- Builds call `swiftc` directly, as GOS SFX Library does, with no Xcode project or SwiftPM. Target: `arm64-apple-macosx14.2`, Swift 5 mode. Core Audio process taps need macOS 14.2.
- Intermediate products go to `~/Library/Caches/GOS5DController-build/` so they don't sync through Dropbox. `dist/` is git-ignored.
- **Signing:** `$GOS_SIGN_IDENTITY`, else the keychain's "Developer ID Application" certificate (currently *GARETH JOHN OWEN (FTC9A5TF7F)*) with the hardened runtime and `Resources/entitlements.plist` (audio-input). The fallback is ad-hoc. Keep a fixed identity, because macOS re-asks for audio-recording permission whenever the signature changes.
- Not notarised or packaged. To install it properly, copy the app to /Applications and switch on Open at login.

### ocaprobe (Terminal check)

```bash
dist/ocaprobe 192.168.1.236 --roots          # read-only: model, name, root roles, power position
dist/ocaprobe 192.168.1.236 --set 1          # power on   (0 = standby)
dist/ocaprobe <ip> --port 30013 --path Settings/Settings_PwrOn   # D80-family
```

Gareth's rule: **always ask before touching network devices**. Read-only probes and power changes on the office 5D were approved for the work above; ask again before doing more.

## How it works

### Amplifier control: OCA / AES70, OCP.1 over TCP (`OCAClient.swift`)

- **Wire format** (big-endian; checked against DeutscheSoft's AES70.js):
  - Message: `0x3B`, version u16 (we send 1), pduSize u32 (bytes after the sync byte), pduType u8, count u16, then the PDUs.
  - Command (type 1 = response required): size u32 = 17 + params, handle u32, target ONo u32, defLevel u16, methodIndex u16, paramCount u8, params.
  - Response (type 3): size u32 = 10 + params, handle u32, status u8, paramCount u8, params.
  - KeepAlive (type 4): u16 seconds.
  - OcaString: u16 code-point count, then UTF-8.
- **Methods used:**

| Method | Object | ID |
|---|---|---|
| OcaBlock.GetMembers | root block ONo 100 | 3.5 (returns ONo + ClassID; blocks start 1.1.3) |
| OcaRoot.GetRole | any object | 1.5 |
| OcaSwitch.GetPosition / SetPosition | power switch | 4.1 / 4.2 |
| OcaDeviceManager.GetDeviceName / GetModelDescription | ONo 1 | 3.4 / 3.6 |

- **Finding the power switch:** the app walks the role path from the root block rather than hard-coding ONos, so other d&b models should work the same way.
- **Per-model values** come from d&b's Bitfocus Companion module (`companion-module-dbaudiotechnik-amps`, `main.js` `getPowerPath`/`getPortFromType`):

| Model | Port | Role path |
|---|---|---|
| 5D | 50014 | `Settings_Box/Settings_PwrOn` |
| 40D / D40 | 50014 | `Settings/Settings_PwrOn` |
| D80 / D20 / 30D / 10D | 30013 | `Settings/Settings_PwrOn` |

- **Positions:** 1 = on, 0 = standby. **Confirmed on the 5D only.** Companion's power *feedback* code inverts the reading for the 5D, which conflicts with its own actions. Our test showed 1 = on. Verify on the first non-5D amp with `ocaprobe` before relying on it.
- **5D root roles seen:** Fixed_Box, Settings_Box, Config_Box, Status_Box, ChStatus_Box, Error_Box, ChErr_Box, Eq_Box, Display_Box, En_En_Box, En_Box, Log_Box, Input_Analog_Box, Input_Dante_Box, InputMonitoring_Analog_Box, InputMonitoring_Dante_Box, GpioIn_Box, PortStatus_Box, ProductTest_Box (ONos 0x10000000–0x10001200).
- **Connection handling (`Amplifier.swift`, `AmpLink`):**
  - One persistent connection per amp. It sends a 9 s keep-alive and polls GetPosition every 3 s.
  - On failure it retries every 10 s, logging each new error once.
  - The 5D needs firmware ≥ 5.0.1 for OCA (d&b TI 321).

### Audio detection (`AudioMonitor.swift`)

- A Core Audio **process tap on the chosen output device** (`CATapDescription(__excludingProcesses: [], andDeviceUID:withStream: 0)`, private, unmuted) inside a private aggregate device that holds **only the tap**. An IOProc takes the peak with `vDSP_maxmgv`. It measures everything any app sends to that device, after mixing, and changes nothing you hear.
- **Gotchas found:**
  1. Adding the watched device as a sub-device of the aggregate, as Apple-style samples do, left the aggregate stopped. The fix was a tap-only aggregate.
  2. A device tap delivers nothing while the device is idle, and an aggregate created then may never start. `Controller.checkMonitor()` runs every second:
     - It follows `kAudioDevicePropertyDeviceIsRunningSomewhere`.
     - "Nothing playing to the device" counts as silence.
     - When the device starts running but the tap isn't delivering, it rebuilds the tap, retrying every 3 s.
     - After 3 failed rebuilds it shows the "can't be measured" warning.
  3. A whole-system tap worked straight away, which proved permission was fine. That diagnostic path is gone, but `AudioMonitor.diagnostics()` is still logged 2 s after each start while the device is running.
- Info.plist carries `NSAudioCaptureUsageDescription` and `NSLocalNetworkUsageDescription`. With either permission missing, the network fails with ENETDOWN/EHOSTUNREACH ("Can't reach it…") and the tap gives no audio.

### Switching logic (`Controller.swift`)

- **Tick:** every 0.1 s it reads the peak. Signal is present when the device is running and the peak is above the threshold.
- **Automatic on:** signal present and the last request wasn't "on" → `wantOn = true` → power on every connected automatic amp that's off.
- **Automatic standby:** no signal for `standbyMinutes` since the last signal (or app start) → `wantOn = false` → standby for automatic amps that are on.
- **Amp (re)connects:**
  - If audio is playing and the amp missed the switch-on, it's switched on.
  - If the amp is **found on while quiet**, it is never switched off on sight. The quiet timer restarts and `wantOn` is cleared. This fixed a bug where, at its first connection (16:41 on 27 Nov), the app put the office 5D into standby immediately, because it had decided "quiet → standby" while the amp was unreachable.
- **By hand** (menu and Status tab): affects all connected amps, or one. Switching on by hand also restarts the quiet timer.
- Every command sent is logged ("Office 5D: sent power on/standby").

## Files

| File | What |
|---|---|
| `Sources/App/App.swift` | `@main`, MenuBarExtra menu, app delegate, `MenuBarMark` (the drawn icon) |
| `Sources/App/Controller.swift` | Settings, signal detection, switching logic, device following, login item, `EventLog` |
| `Sources/App/Amplifier.swift` | `AmpModel` (port/path per model), `AmpConfig`, `AmpLink` (connection, polling, setPower) |
| `Sources/App/OCAClient.swift` | OCP.1 client on Network.framework |
| `Sources/App/AudioMonitor.swift` | Output device list, running state, process tap and level |
| `Sources/App/SettingsView.swift` | Settings window: Status / Amplifiers / Audio / Activity |
| `Sources/App/Theme.swift` | Palette, logo, console button, status LED (from SFX Library's Theme.swift) |
| `Sources/Probe/main.swift` | `ocaprobe` CLI (shares OCAClient.swift) |
| `Resources/` | Info.plist, entitlements, AppIcon.icns and gos-logo.png (copied from SFX Library) |
| `scripts/build.sh` | Build and sign |

## Known limits and ideas for next

- **The tap only sees this Mac's audio.** Sound reaching the amp from elsewhere on the Dante network isn't detected. Possible next step: read the 5D's own input level or input-monitoring objects over OCA (`Input_Dante_Box` / `InputMonitoring_Dante_Box`).
- **Missed start:** a d&b amp takes a few seconds to wake, so the start of the first sound after standby is lost. A pre-roll isn't possible from a tap.
- **DAWs:** a DAW holding the device open keeps it "running"; detection then relies on the threshold alone.
- **Polling, not subscriptions:** the app doesn't use OCA notifications (AddSubscription via ONo 4), just polls every 3 s. That's fine for one or a few amps.
- **No notarisation, installer or updater yet.** SFX Library's `package.sh` / `AppUpdater` are the model if needed.
- **Not yet observed running:** automatic standby after the quiet period, and power control of non-5D models.
- **The d&b logo:** the menu bar mark imitates it. Fine for an internal tool; don't ship it publicly without checking d&b's trademark terms.

## Reference sources

- d&b Bitfocus Companion module: https://github.com/bitfocus/companion-module-dbaudiotechnik-amps
- AES70.js (wire format reference): https://github.com/DeutscheSoft/AES70.js
- d&b TI 321 (Crestron module; 5D needs firmware ≥ 5.0.1 for OCA): https://www.dbaudio.com/assets/products/downloads/ti/dbaudio-technical-information-ti-321-1.3-en.pdf
