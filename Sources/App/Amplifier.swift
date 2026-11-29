import Foundation

/// d&b amplifier families, with the OCA port and power switch each uses (from d&b's Bitfocus Companion module).
enum AmpModel: String, Codable, CaseIterable, Identifiable {
    case d5 = "5D"
    case d40 = "40D / D40"
    case d80 = "D80 / D20 / 30D / 10D"
    var id: String { rawValue }

    var port: UInt16 {
        switch self {
        case .d5, .d40: return 50014
        case .d80: return 30013
        }
    }

    var powerRolePath: String {
        switch self {
        case .d5: return "Settings_Box/Settings_PwrOn"
        case .d40, .d80: return "Settings/Settings_PwrOn"
        }
    }

    /// Power switch positions.
    var onPosition: UInt16 { 1 }
    var standbyPosition: UInt16 { 0 }
}

/// One amplifier as set up in Settings.
struct AmpConfig: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String = "5D"
    var host: String = ""
    var model: AmpModel = .d5
    /// Switched by the audio (off: only by hand).
    var automatic = true
}

enum AmpLinkState: Equatable {
    case idle            // no address
    case connecting
    case connected
    case offline(String)
}

/// Keeps a connection to one amplifier: finds its power switch, reads it every few seconds and sets it on request.
@MainActor
final class AmpLink: ObservableObject, Identifiable {
    let config: AmpConfig
    nonisolated var id: UUID { config.id }

    @Published private(set) var state: AmpLinkState = .idle
    /// nil until read.
    @Published private(set) var isOn: Bool?
    @Published private(set) var deviceName: String?
    @Published private(set) var modelLine: String?
    @Published private(set) var lastError: String?
    /// The loss has been logged: retries may alternate between errors, so log once until it reconnects.
    private var reportedLoss = false

    /// Told whenever the connection (re)establishes, so the controller can apply the wanted state.
    var onConnected: ((AmpLink) -> Void)?
    /// Told when the power state read from the amplifier changes.
    var onPowerChanged: ((AmpLink, Bool) -> Void)?

    private var task: Task<Void, Never>?
    private var connection: OCAConnection?
    private var powerONo: UInt32?
    private static let pollSeconds: UInt64 = 3

    init(config: AmpConfig) { self.config = config }

    func start() {
        guard task == nil else { return }
        guard !config.host.trimmingCharacters(in: .whitespaces).isEmpty else { state = .idle; return }
        task = Task { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel()
        task = nil
        connection?.close()
        connection = nil
        powerONo = nil
    }

    private func run() async {
        while !Task.isCancelled {
            let c = OCAConnection(host: config.host.trimmingCharacters(in: .whitespaces), port: config.model.port)
            do {
                state = .connecting
                try await c.connect()
                connection = c
                if let m = try? await c.modelDescription() { modelLine = "\(m.name) · firmware \(m.version)" }
                deviceName = try? await c.deviceName()
                powerONo = try await c.find(rolePath: config.model.powerRolePath)
                c.sendKeepAlive(seconds: UInt16(Self.pollSeconds * 3))
                try await readPower()
                state = .connected
                lastError = nil
                reportedLoss = false
                onConnected?(self)
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: Self.pollSeconds * 1_000_000_000)
                    try await readPower()
                }
            } catch {
                c.close()
                connection = nil
                powerONo = nil
                if Task.isCancelled { break }
                let why = error.localizedDescription
                if !reportedLoss { EventLog.add("\(config.name): \(why)"); reportedLoss = true }
                state = .offline(why)
                lastError = why
                isOn = nil
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
    }

    private func readPower() async throws {
        guard let c = connection, let ono = powerONo else { throw OCAError.notConnected }
        let on = try await c.switchPosition(ono) == config.model.onPosition
        if isOn != on {
            let first = isOn == nil
            isOn = on
            if !first { onPowerChanged?(self, on) }
        }
    }

    /// Returns false (and records why) if the amplifier couldn't be told.
    @discardableResult
    func setPower(_ on: Bool) async -> Bool {
        guard let c = connection, let ono = powerONo, state == .connected else {
            lastError = "Not connected"
            return false
        }
        do {
            try await c.setSwitchPosition(ono, on ? config.model.onPosition : config.model.standbyPosition)
            EventLog.add("\(config.name): sent \(on ? "power on" : "standby")")
            isOn = on
            return true
        } catch {
            lastError = error.localizedDescription
            EventLog.add("\(config.name): couldn't switch \(on ? "on" : "to standby"): \(error.localizedDescription)")
            return false
        }
    }
}
