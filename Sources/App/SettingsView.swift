import AppKit
import SwiftUI

/// Settings: Status (signal meter, amplifiers, switching by hand), Amplifiers, Audio and Activity. Styled like
/// GOS SFX Library Server: its Dark/Light palette and the GOS logo in an amber-ruled header.
struct SettingsView: View {
    @ObservedObject var controller: Controller
    @State private var tab = 0

    var body: some View {
        VStack(spacing: 0) {
            Header(controller: controller)
            TabView(selection: $tab) {
                StatusTab(controller: controller).tabItem { Text("Status") }.tag(0)
                AmplifiersTab(controller: controller).tabItem { Text("Amplifiers") }.tag(1)
                AudioTab(controller: controller).tabItem { Text("Audio") }.tag(2)
                ActivityTab(controller: controller).tabItem { Text("Activity") }.tag(3)
            }
            .padding(16)
        }
        .background(Theme.background)
        .tint(Theme.amber)
        .preferredColorScheme(Theme.colorScheme)
        .id(controller.uiStyle)
        .frame(minWidth: 720, minHeight: 520)
    }
}

/// Logo, name, the summary and a status light, over an amber rule.
struct Header: View {
    @ObservedObject var controller: Controller

    private var light: Color {
        if controller.anyOffline || controller.monitorProblem != nil { return Theme.danger }
        if controller.anyOn { return Theme.ledGreen }
        return Theme.textMuted
    }

    var body: some View {
        HStack(spacing: 12) {
            GOSLogo().frame(height: Theme.p.logoHeight)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("GOS 5D Controller").font(.system(size: Theme.p.titleFont, weight: .bold)).foregroundStyle(Theme.text)
                    if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                        Text("v\(v)").font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(Theme.amberText)
                    }
                }
                Text(controller.statusLine).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            StatusLED(colour: light, glow: controller.anyOn).help(controller.statusLine)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Theme.panel)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.amber).frame(height: Theme.p.headerRule) }
    }
}

/// The Settings window, managed by hand so the menu and the first launch can both open it in an app with no
/// Dock icon (it's brought to the front each time).
@MainActor
enum SettingsWindow {
    private static var window: NSWindow?

    static func show(_ controller: Controller) {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "GOS 5D Controller"
            w.isReleasedWhenClosed = false
            w.contentViewController = NSHostingController(rootView: SettingsView(controller: controller))
            w.setContentSize(NSSize(width: 820, height: 600))
            w.center()
            window = w
        }
        controller.refreshDevices()
        applyAppearance()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    static func applyAppearance() {
        window?.appearance = Theme.appearance
        window?.backgroundColor = Theme.nsBackground
    }
}

struct StatusRow: View {
    let symbol: String
    let colour: Color
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(colour).frame(width: 16)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Status

struct StatusTab: View {
    @ObservedObject var controller: Controller

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(controller.deviceName).foregroundStyle(Theme.text)
                        Spacer()
                        Text(controller.levelDB <= -119 ? "silent" : String(format: "%.0f dBFS", controller.levelDB))
                            .font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.textSecondary)
                    }
                    LevelMeter(levelDB: controller.levelDB, thresholdDB: controller.thresholdDB, signal: controller.signalPresent)
                        .frame(height: 14)
                }
                if let problem = controller.monitorProblem {
                    VStack(alignment: .leading, spacing: 6) {
                        StatusRow(symbol: "exclamationmark.triangle.fill", colour: .orange, text: problem)
                        Text("macOS asks once whether this app may record audio (it only measures the level). If you said no: System Settings → Privacy & Security → Screen & System Audio Recording → System Audio Recording Only, switch on GOS 5D Controller, then quit and reopen it.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("Open Privacy Settings") { controller.openAudioPrivacySettings() }
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                }
                StatusRow(symbol: controller.signalPresent ? "waveform" : "waveform.slash",
                          colour: controller.signalPresent ? Theme.ledGreen : .secondary,
                          text: signalLine)
            } header: { Text("Audio") }

            Section {
                ForEach(controller.links) { link in
                    AmpStatusRow(controller: controller, link: link)
                }
                if controller.links.isEmpty {
                    Text("No amplifiers yet: add them under Amplifiers.").foregroundStyle(.secondary)
                }
                HStack {
                    Button("All On") { controller.powerAll(true) }
                        .buttonStyle(ConsoleButtonStyle(prominent: true))
                    Button("All to Standby") { controller.powerAll(false) }
                        .buttonStyle(ConsoleButtonStyle())
                    Spacer()
                    Toggle("Switch automatically", isOn: $controller.automatic)
                }
            } header: { Text("Amplifiers") }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var signalLine: String {
        if controller.signalPresent { return "Audio playing" }
        var s = "Quiet"
        if let last = controller.lastSignal { s += " since \(last.formatted(date: .omitted, time: .standard))" }
        if let secs = controller.secondsToStandby, controller.anyOn {
            s += " · standby in \(ControllerMenu.clock(secs))"
        }
        if !controller.automatic { s += " · automatic switching is off" }
        return s
    }
}

struct AmpStatusRow: View {
    @ObservedObject var controller: Controller
    @ObservedObject var link: AmpLink

    private var colour: Color {
        switch link.state {
        case .connected: return link.isOn == true ? Theme.ledGreen : Theme.amber
        case .connecting: return Theme.textMuted
        case .idle: return Theme.textMuted
        case .offline: return Theme.danger
        }
    }

    private var detail: String {
        switch link.state {
        case .connected:
            let power = link.isOn == true ? "On" : "Standby"
            return [power, link.deviceName, link.modelLine].compactMap { $0 }.joined(separator: " · ")
        case .connecting: return "Connecting to \(link.config.host)…"
        case .idle: return "No IP address"
        case .offline(let why): return "\(link.config.host): \(why)"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            StatusLED(colour: colour, glow: link.isOn == true, size: 9)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(link.config.name).fontWeight(.semibold)
                    if !link.config.automatic {
                        Text("by hand only").font(.caption).foregroundStyle(Theme.amberText)
                    }
                }
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Button(link.isOn == true ? "Standby" : "On") { controller.power(link, link.isOn != true) }
                .buttonStyle(ConsoleButtonStyle(active: link.isOn == true))
                .disabled(link.state != .connected)
        }
    }
}

/// Horizontal peak meter, −90…0 dBFS, with the threshold marked.
struct LevelMeter: View {
    let levelDB: Double
    let thresholdDB: Double
    let signal: Bool
    static let floor = -90.0

    private func x(_ db: Double, _ width: CGFloat) -> CGFloat {
        CGFloat((min(0, max(Self.floor, db)) - Self.floor) / -Self.floor) * width
    }

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(Theme.meterBackground)
                RoundedRectangle(cornerRadius: 3)
                    .fill(LinearGradient(colors: [Color(hex: 0x2E9E3A), Color(hex: 0x4AC24A), Theme.amber, Theme.danger],
                                         startPoint: .leading, endPoint: .trailing))
                    .mask(alignment: .leading) { Rectangle().frame(width: x(levelDB, g.size.width)) }
                    .opacity(signal ? 1 : 0.55)
                Rectangle().fill(Theme.text).frame(width: 2).offset(x: x(thresholdDB, g.size.width) - 1)
                    .help(String(format: "Threshold %.0f dBFS", thresholdDB))
            }
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(Theme.border, lineWidth: 1))
        }
    }
}

// MARK: - Amplifiers

struct AmplifiersTab: View {
    @ObservedObject var controller: Controller

    var body: some View {
        Form {
            Section {
                ForEach($controller.amps) { $amp in
                    AmpEditor(amp: $amp, remove: { controller.removeAmp(amp.id) })
                }
                Button("Add Amplifier") { controller.addAmp() }
                    .buttonStyle(ConsoleButtonStyle())
            } header: { Text("Amplifiers") } footer: {
                Text("Each amplifier is controlled over its network port with d&b's OCA (AES70) remote protocol: the 5D and 40D/D40 on TCP 50014, the others on 30013. Amplifiers switched by hand only stay as they are when the audio starts or stops. Changes apply straight away.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}

/// One amplifier's settings. Text is committed on Return or leaving the field, so the connection isn't
/// restarted at every keystroke.
struct AmpEditor: View {
    @Binding var amp: AmpConfig
    let remove: () -> Void
    @State private var name = ""
    @State private var host = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                TextField("Name", text: $name, onCommit: commit)
                    .frame(width: 170)
                TextField("IP address", text: $host, onCommit: commit)
                    .frame(width: 150)
                    .font(.body.monospacedDigit())
                Picker("", selection: $amp.model) {
                    ForEach(AmpModel.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .frame(width: 190)
                Spacer()
                Button(role: .destructive, action: remove) { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .help("Remove this amplifier")
            }
            Toggle("Switch with the audio", isOn: $amp.automatic)
                .font(.callout)
        }
        .padding(.vertical, 4)
        .onAppear { name = amp.name; host = amp.host }
        .onChange(of: amp.id) { name = amp.name; host = amp.host }
        .onDisappear(perform: commit)
        .onChange(of: name) { commitName() }
    }

    private func commitName() {
        let n = name.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty, n != amp.name { amp.name = n }
    }

    private func commit() {
        commitName()
        let h = host.trimmingCharacters(in: .whitespaces)
        if h != amp.host { amp.host = h }
    }
}

// MARK: - Audio

struct AudioTab: View {
    @ObservedObject var controller: Controller

    var body: some View {
        Form {
            Section {
                Picker("Watch output device", selection: $controller.deviceUID) {
                    if !controller.devices.contains(where: { $0.uid == controller.deviceUID }) {
                        Text(controller.deviceUID.isEmpty ? "Choose…" : "\(controller.deviceName)").tag(controller.deviceUID)
                    }
                    ForEach(controller.devices) { d in
                        Text("\(d.name)  (\(d.channels) out)").tag(d.uid)
                    }
                }
                HStack {
                    Spacer()
                    Button("Look for Devices Again") { controller.refreshDevices() }
                        .buttonStyle(ConsoleButtonStyle())
                }
            } header: { Text("Device") } footer: {
                Text("Everything any app on this Mac sends to this device is measured (not recorded). Audio reaching the amplifiers from elsewhere on the Dante network isn't seen.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Audio counts above")
                        Spacer()
                        Text(String(format: "%.0f dBFS", controller.thresholdDB)).monospacedDigit().foregroundStyle(Theme.amberText)
                    }
                    Slider(value: $controller.thresholdDB, in: -90 ... -20, step: 1)
                    LevelMeter(levelDB: controller.levelDB, thresholdDB: controller.thresholdDB, signal: controller.signalPresent)
                        .frame(height: 10)
                }
                Stepper(value: $controller.standbyMinutes, in: 1 ... 240) {
                    HStack {
                        Text("Standby after quiet for")
                        Spacer()
                        Text("\(controller.standbyMinutes) min").monospacedDigit().foregroundStyle(Theme.amberText)
                    }
                }
                Toggle("Switch automatically", isOn: $controller.automatic)
            } header: { Text("Switching") } footer: {
                Text("Amplifiers switch on as soon as audio goes above the threshold (a d&b amplifier takes a few seconds to wake, so the very start may be missed) and to standby once it has stayed below it for the time set.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Open at login", isOn: Binding(get: { controller.startsAtLogin }, set: { controller.setStartsAtLogin($0) }))
                Picker("Appearance", selection: $controller.uiStyle) {
                    ForEach(UIStyle.allCases) { Text($0.name).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 260)
            } header: { Text("App") }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}

// MARK: - Activity

struct ActivityTab: View {
    @ObservedObject var controller: Controller

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            List(controller.events) { e in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(e.date.formatted(date: .abbreviated, time: .standard))
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.textSecondary)
                        .frame(width: 150, alignment: .leading)
                    Text(e.text).textSelection(.enabled)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.panel.opacity(0.4), in: RoundedRectangle(cornerRadius: Theme.p.radius))
            HStack {
                Spacer()
                Button("Open Log File") { NSWorkspace.shared.open(EventLog.logURL) }
                    .buttonStyle(ConsoleButtonStyle())
            }
        }
    }
}
