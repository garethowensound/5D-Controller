import AppKit
import Combine
import CoreAudio
import Foundation
import ServiceManagement

/// The app's brain: watches the chosen output device and switches the amplifiers on when audio arrives and to
/// standby once it has been quiet for the chosen time.
@MainActor
final class Controller: ObservableObject {
    // MARK: Settings (saved)

    @Published var amps: [AmpConfig] { didSet { if amps != oldValue { saveAmps(); rebuildLinks() } } }
    @Published var deviceUID: String { didSet { if deviceUID != oldValue { defaults.set(deviceUID, forKey: Keys.device); restartMonitor() } } }
    /// Audio louder than this counts as signal.
    @Published var thresholdDB: Double { didSet { defaults.set(thresholdDB, forKey: Keys.threshold) } }
    /// Quiet for this long → standby.
    @Published var standbyMinutes: Int { didSet { defaults.set(standbyMinutes, forKey: Keys.standby) } }
    @Published var automatic: Bool {
        didSet {
            defaults.set(automatic, forKey: Keys.automatic)
            EventLog.add(automatic ? "Automatic switching on" : "Automatic switching off")
            if automatic { lastSignal = signalPresent ? Date() : lastSignal }
        }
    }
    @Published var uiStyle: UIStyle {
        didSet { defaults.set(uiStyle.rawValue, forKey: "uiStyle"); Theme.style = uiStyle; SettingsWindow.applyAppearance() }
    }
    @Published private(set) var startsAtLogin = SMAppService.mainApp.status == .enabled

    // MARK: Live state

    @Published private(set) var links: [AmpLink] = []
    @Published private(set) var devices: [AudioOutputDevice] = []
    /// Peak level over the last moment, dBFS (−120 when silent).
    @Published private(set) var levelDB: Double = -120
    @Published private(set) var signalPresent = false
    @Published private(set) var lastSignal: Date?
    @Published private(set) var monitorProblem: String?
    /// What automatic switching last asked for (nil: nothing yet).
    @Published private(set) var wantOn: Bool?
    @Published private(set) var now = Date()
    @Published private(set) var events: [EventLog.Entry] = []

    private let defaults = UserDefaults.standard
    private let monitor = AudioMonitor()
    private var meterTimer: Timer?
    private var healthTimer: Timer?
    private var startedAt = Date()
    private var didLaunch = false
    private var deviceListener: AudioObjectPropertyListenerBlock?

    private enum Keys {
        static let amps = "amplifiers", device = "monitoredDeviceUID", threshold = "thresholdDB"
        static let standby = "standbyMinutes", automatic = "automatic"
    }

    init() {
        let d = UserDefaults.standard
        amps = (d.data(forKey: Keys.amps)).flatMap { try? JSONDecoder().decode([AmpConfig].self, from: $0) }
            ?? [AmpConfig(name: "Office 5D", host: "192.168.1.236", model: .d5, automatic: true)]
        deviceUID = d.string(forKey: Keys.device) ?? ""
        thresholdDB = d.object(forKey: Keys.threshold) as? Double ?? -60
        standbyMinutes = d.object(forKey: Keys.standby) as? Int ?? 15
        automatic = d.object(forKey: Keys.automatic) as? Bool ?? true
        uiStyle = UIStyle(saved: d.string(forKey: "uiStyle"))
        Theme.style = uiStyle
        EventLog.onChange = { [weak self] in self?.events = EventLog.entries }
    }

    func launch() {
        EventLog.add("Started from \(Bundle.main.bundlePath)")
        // `open -a "GOS 5D Controller" --args --open-at-login` (used when installing) turns on Open at Login.
        if CommandLine.arguments.contains("--open-at-login") { setStartsAtLogin(true) }
        refreshDevices()
        if deviceUID.isEmpty, let digiface = devices.first(where: { $0.name.localizedCaseInsensitiveContains("Digiface") }) {
            deviceUID = digiface.uid
        }
        didLaunch = true
        rebuildLinks()
        restartMonitor()
        watchDeviceList()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        healthTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkMonitor() }
        }
        if amps.allSatisfy({ $0.host.isEmpty }) || deviceUID.isEmpty { SettingsWindow.show(self) }
    }

    func shutDown() {
        monitor.stop()
        links.forEach { $0.stop() }
        EventLog.add("Quit")
    }

    // MARK: Signal and switching

    private var smoothedDB: Double = -120

    private func tick() {
        let t = Date()
        if Int(t.timeIntervalSince1970) != Int(now.timeIntervalSince1970) { now = t }   // countdown: once a second
        let (peak, flowing) = monitor.takePeak()
        let db = peak > 0 ? Double(20 * log10(peak)) : -120
        // Meter: instant attack, gentle fall.
        smoothedDB = db > smoothedDB ? db : max(db, smoothedDB - 2)
        levelDB = smoothedDB
        if flowing != tapFlowing {
            EventLog.add(flowing ? "Measuring the level of \(deviceName)" : "Level measurement paused")
        }
        tapFlowing = flowing

        // Nothing playing to the device counts as silence.
        let present = deviceActive && db > thresholdDB
        if present { lastSignal = t }
        if present != signalPresent { signalPresent = present }
        guard automatic else { return }

        if present && wantOn != true {
            wantOn = true
            EventLog.add(String(format: "Audio detected (%.0f dBFS): switching on", db))
            switchAutomatic(on: true)
        } else if !present && wantOn != false {
            let quietSince = lastSignal ?? startedAt
            if t.timeIntervalSince(quietSince) >= Double(standbyMinutes * 60) {
                wantOn = false
                EventLog.add("No audio for \(standbyMinutes) min: switching to standby")
                switchAutomatic(on: false)
            }
        }
    }

    /// Seconds until automatic standby, when the amplifiers are on and it's quiet.
    var secondsToStandby: Int? {
        guard automatic, wantOn != false, !signalPresent else { return nil }
        let quietSince = lastSignal ?? startedAt
        return max(0, Int(Double(standbyMinutes * 60) - now.timeIntervalSince(quietSince)))
    }

    private func switchAutomatic(on: Bool) {
        for link in links where link.config.automatic && link.state == .connected && link.isOn != on {
            Task { await link.setPower(on) }
        }
    }

    /// By hand, from the menu or Settings: every amplifier (automatic or not).
    func powerAll(_ on: Bool) {
        EventLog.add(on ? "All amplifiers on (by hand)" : "All amplifiers to standby (by hand)")
        if on { lastSignal = Date() }
        wantOn = on
        for link in links where link.state == .connected { Task { await link.setPower(on) } }
    }

    func power(_ link: AmpLink, _ on: Bool) {
        EventLog.add("\(link.config.name) \(on ? "on" : "to standby") (by hand)")
        if on { lastSignal = Date() }
        Task { await link.setPower(on) }
    }

    // MARK: Amplifiers

    private func rebuildLinks() {
        // Keep connections whose settings didn't change.
        var kept: [AmpLink] = []
        for config in amps {
            if let existing = links.first(where: { $0.config == config }) {
                kept.append(existing)
            } else {
                let link = AmpLink(config: config)
                link.onConnected = { [weak self] link in self?.connected(link) }
                link.onPowerChanged = { link, on in
                    EventLog.add("\(link.config.name) is now \(on ? "on" : "in standby")")
                }
                link.start()
                kept.append(link)
            }
        }
        for old in links where !kept.contains(where: { $0 === old }) { old.stop() }
        links = kept
        // The header and menu summarise the amplifiers, so their changes are ours too.
        linkWatchers = kept.map { $0.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() } }
    }
    private var linkWatchers: [AnyCancellable] = []

    private func connected(_ link: AmpLink) {
        EventLog.add("\(link.config.name) connected (\(link.isOn == true ? "on" : "standby"))")
        guard automatic, link.config.automatic else { return }
        if wantOn == true, link.isOn == false {
            // Audio is playing and it missed the switch-on: catch up.
            Task { await link.setPower(true) }
        } else if wantOn != true, link.isOn == true {
            // Found on while it's quiet: never switch it off on sight (someone may have just turned it on).
            // It gets a full quiet period from now before automatic standby.
            lastSignal = Date()
            wantOn = nil
        }
    }

    func addAmp() {
        amps.append(AmpConfig(name: "Amplifier \(amps.count + 1)", host: "", model: .d5, automatic: true))
    }

    func removeAmp(_ id: UUID) { amps.removeAll { $0.id == id } }

    private func saveAmps() {
        if let data = try? JSONEncoder().encode(amps) { defaults.set(data, forKey: Keys.amps) }
    }

    // MARK: Audio device

    func refreshDevices() { devices = AudioMonitor.outputDevices() }

    var deviceName: String {
        devices.first(where: { $0.uid == deviceUID })?.name ?? (deviceUID.isEmpty ? "No device chosen" : "Device not connected")
    }

    private func restartMonitor() {
        guard didLaunch else { return }   // launch() starts it once the saved settings are in
        monitor.stop()
        guard !deviceUID.isEmpty else { monitorProblem = "Choose the audio device to watch"; return }
        do {
            try monitor.start(deviceUID: deviceUID)
            if failedRestarts == 0 { EventLog.add("Watching \(deviceName)") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, AudioMonitor.isRunning(uid: self.deviceUID) else { return }
                EventLog.add("Audio monitor: \(self.monitor.diagnostics())")
            }
        } catch {
            monitorProblem = error.localizedDescription
            EventLog.add("Can't watch \(deviceName): \(error.localizedDescription)")
        }
    }

    /// Something is playing to the watched device (macOS has it running).
    @Published private(set) var deviceActive = false
    private var tapFlowing = false
    private var lastRestart = Date.distantPast
    private var failedRestarts = 0

    /// Every second: follow the device. An idle device gives the tap nothing, so the tap is (re)started once
    /// something plays to it and isn't yet measuring.
    private func checkMonitor() {
        guard !deviceUID.isEmpty else { return }
        guard AudioMonitor.deviceID(forUID: deviceUID) != nil else {
            if monitor.isRunning { monitor.stop(); EventLog.add("\(deviceName) disconnected") }
            deviceActive = false
            monitorProblem = "The audio device isn't connected"
            return
        }
        let active = AudioMonitor.isRunning(uid: deviceUID)
        if active != deviceActive {
            deviceActive = active
            EventLog.add(active ? "Something started playing to \(deviceName)" : "Nothing playing to \(deviceName)")
        }
        if !active || tapFlowing {
            failedRestarts = 0
            if monitorProblem != nil, monitor.isRunning || !active { monitorProblem = nil }
            if !monitor.isRunning, Date().timeIntervalSince(lastRestart) > 5 { lastRestart = Date(); restartMonitor() }
            return
        }
        // Playing, but the tap isn't delivering: start it again (it may have been made while the device was idle).
        guard Date().timeIntervalSince(lastRestart) > 3 else { return }
        lastRestart = Date()
        failedRestarts += 1
        restartMonitor()
        if failedRestarts >= 3 {
            monitorProblem = "Audio is playing to \(deviceName) but can't be measured (is audio recording allowed for this app?)"
        }
    }

    private func watchDeviceList() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                self?.refreshDevices()
                self?.checkMonitor()
            }
        }
        deviceListener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
    }

    func openAudioPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Login item

    func setStartsAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            EventLog.add("Couldn't change Open at Login: \(error.localizedDescription)")
        }
        startsAtLogin = SMAppService.mainApp.status == .enabled
        EventLog.add("Open at Login is \(startsAtLogin ? "on" : "off")"
            + (SMAppService.mainApp.status == .requiresApproval ? " (needs approval in System Settings → General → Login Items)" : ""))
    }

    // MARK: Summary for the menu and header

    var anyOn: Bool { links.contains { $0.isOn == true } }
    /// An amp with an address that isn't connected right now. Retries pass through "connecting", so that
    /// counts too: the icon stays dimmed from the moment an amp is lost until it's actually back.
    var anyOffline: Bool { links.contains { $0.state != .connected && $0.state != .idle } }

    var statusLine: String {
        let on = links.filter { $0.isOn == true }.count
        let ampsPart: String
        if links.isEmpty { ampsPart = "No amplifiers set up" }
        else if links.count == 1 { ampsPart = on == 1 ? "Amplifier on" : (links[0].isOn == false ? "Amplifier in standby" : "Amplifier not connected") }
        else { ampsPart = "\(on) of \(links.count) amplifiers on" }
        let signalPart = signalPresent ? "audio playing" : "quiet"
        return "\(ampsPart) · \(signalPart)" + (automatic ? "" : " · automatic switching off")
    }

    var menuBarState: MenuBarMark.State {
        if anyOffline || monitorProblem != nil { return .problem }
        return anyOn ? .on : .standby
    }
}

/// A short list of what happened, shown in Settings and written to ~/Library/Logs/GOS 5D Controller.log.
@MainActor
enum EventLog {
    struct Entry: Identifiable {
        let id = UUID()
        let date: Date
        let text: String
    }
    private(set) static var entries: [Entry] = []
    static var onChange: (() -> Void)?

    private static let fileURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("GOS 5D Controller.log")
    }()
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func add(_ text: String) {
        let e = Entry(date: Date(), text: text)
        entries.insert(e, at: 0)
        if entries.count > 200 { entries.removeLast(entries.count - 200) }
        onChange?()
        let line = "\(stamp.string(from: e.date))  \(text)\n"
        if let h = try? FileHandle(forWritingTo: fileURL) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? Data(line.utf8).write(to: fileURL)
        }
    }

    static var logURL: URL { fileURL }
}
