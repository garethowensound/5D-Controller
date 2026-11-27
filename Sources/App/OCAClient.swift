import Foundation
import Network

/// A small OCA (AES70) client speaking OCP.1 over TCP — just enough to find an object by its role path, read
/// a switch's position and set it. The wire format follows AES70-3 (checked against DeutscheSoft's AES70.js):
///
///   message  = 0x3B, version u16, pduSize u32 (bytes after the sync byte), pduType u8, count u16, PDUs…
///   command  = size u32 (17 + params), handle u32, target ONo u32, defLevel u16, methodIndex u16, paramCount u8, params
///   response = size u32 (10 + params), handle u32, status u8, paramCount u8, params
///
/// All integers are big-endian. Strings are a u16 count of code points followed by UTF-8.
enum OCAError: LocalizedError {
    case notConnected
    case timeout
    case status(UInt8)
    case badReply(String)
    case roleNotFound(String)
    case closed(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected"
        case .timeout: return "No reply from the amplifier"
        case .status(let s): return "The amplifier refused the command (OCA status \(s))"
        case .badReply(let why): return "Unexpected reply: \(why)"
        case .roleNotFound(let path): return "This amplifier has no \(path) (is the model right?)"
        case .closed(let why): return why
        }
    }
}

/// One TCP connection to one OCA device. Calls may be made from any thread; replies are matched by handle.
final class OCAConnection: @unchecked Sendable {
    let host: String
    let port: UInt16
    /// Called once, on the connection's queue, when the connection drops after it was established.
    var onClose: (@Sendable (String) -> Void)?

    private let queue = DispatchQueue(label: "com.garethowensound.5dcontroller.oca")
    private var connection: NWConnection?
    private var nextHandle: UInt32 = 1
    private var pending: [UInt32: (Result<[UInt8], Error>) -> Void] = [:]
    private var buffer: [UInt8] = []
    private var isOpen = false
    private var closedReason: String?

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    // MARK: Connecting

    func connect(timeout: TimeInterval = 4) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let nwPort = NWEndpoint.Port(rawValue: self.port) else {
                    cont.resume(throwing: OCAError.closed("Bad port \(self.port)")); return
                }
                let tcp = NWProtocolTCP.Options()
                tcp.connectionTimeout = Int(timeout.rounded(.up))
                tcp.noDelay = true
                let c = NWConnection(host: NWEndpoint.Host(self.host), port: nwPort, using: NWParameters(tls: nil, tcp: tcp))
                self.connection = c
                var resumed = false
                let finish: (Error?) -> Void = { error in
                    guard !resumed else { return }
                    resumed = true
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
                // The connection holds this handler until it's cancelled, which every ending path does.
                c.stateUpdateHandler = { [self] state in
                    switch state {
                    case .ready:
                        self.isOpen = true
                        self.receive()
                        finish(nil)
                    case .waiting(let e):
                        // Refused or unreachable: Network keeps retrying quietly; give up and say why.
                        finish(OCAError.closed(Self.describe(e)))
                        c.cancel()
                    case .failed(let e):
                        finish(OCAError.closed(Self.describe(e)))
                        self.shutDown(Self.describe(e))
                    case .cancelled:
                        finish(OCAError.closed("Connection closed"))
                        self.shutDown("Connection closed")
                    default:
                        break
                    }
                }
                c.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + timeout + 0.5) {
                    if !resumed { finish(OCAError.timeout); c.cancel() }
                }
            }
        }
    }

    func close() {
        queue.async { self.connection?.cancel() }
    }

    private static func describe(_ e: NWError) -> String {
        switch e {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return "Connection refused (is it the right model? 5D and 40D use port 50014, others 30013)"
            case .ETIMEDOUT: return "Amplifier didn't answer"
            // macOS reports these while Local Network access isn't allowed, as well as when nothing answers.
            case .EHOSTUNREACH, .EHOSTDOWN, .ENETDOWN, .ENETUNREACH:
                return "Can't reach it: check its IP address and that it's on this network, and that Local Network access is allowed (System Settings → Privacy & Security → Local Network)"
            default: return "Network error: \(code)"
            }
        default: return e.localizedDescription
        }
    }

    /// On the queue: fail everything waiting and report the drop once.
    private func shutDown(_ reason: String) {
        guard closedReason == nil else { return }
        closedReason = reason
        let wasOpen = isOpen
        isOpen = false
        let waiting = pending
        pending.removeAll()
        for (_, reply) in waiting { reply(.failure(OCAError.closed(reason))) }
        if wasOpen { onClose?(reason) }
    }

    // MARK: Sending

    /// Calls method `level.index` on object `ono` and returns the reply's parameter bytes.
    func call(_ ono: UInt32, _ level: UInt16, _ index: UInt16, params: [UInt8] = [], paramCount: UInt8 = 0,
              timeout: TimeInterval = 4) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[UInt8], Error>) in
            queue.async {
                guard self.isOpen, let c = self.connection else {
                    cont.resume(throwing: OCAError.closed(self.closedReason ?? "Not connected")); return
                }
                let handle = self.nextHandle
                self.nextHandle = self.nextHandle == UInt32.max ? 1 : self.nextHandle + 1
                self.pending[handle] = { cont.resume(with: $0) }

                var cmd = Bytes()
                cmd.u32(UInt32(17 + params.count))
                cmd.u32(handle)
                cmd.u32(ono)
                cmd.u16(level)
                cmd.u16(index)
                cmd.u8(paramCount)
                cmd.append(params)
                let message = Self.message(type: 1, pdu: cmd.bytes)   // 1 = command, response required

                c.send(content: Data(message), completion: .contentProcessed { [self] error in
                    guard let error else { return }
                    if let reply = self.pending.removeValue(forKey: handle) {
                        reply(.failure(OCAError.closed(Self.describe(error))))
                    }
                })
                self.queue.asyncAfter(deadline: .now() + timeout) {
                    if let reply = self.pending.removeValue(forKey: handle) { reply(.failure(OCAError.timeout)) }
                }
            }
        }
    }

    /// Tells the device we'll send something at least every `seconds` (our polling does).
    func sendKeepAlive(seconds: UInt16) {
        queue.async {
            guard self.isOpen, let c = self.connection else { return }
            var b = Bytes()
            b.u16(seconds)
            c.send(content: Data(Self.message(type: 4, pdu: b.bytes)), completion: .contentProcessed { _ in })
        }
    }

    private static func message(type: UInt8, pdu: [UInt8]) -> [UInt8] {
        var m = Bytes()
        m.u8(0x3B)
        m.u16(1)                          // protocol version 1 (AES70-2015): understood by every d&b amplifier
        m.u32(UInt32(9 + pdu.count))      // header after the sync byte (9) + the PDU
        m.u8(type)
        m.u16(1)
        m.append(pdu)
        return m.bytes
    }

    // MARK: Receiving

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(contentsOf: data)
                do { try self.parse() } catch {
                    self.connection?.cancel()
                    self.shutDown("Bad data from amplifier: \(error.localizedDescription)")
                    return
                }
            }
            if let error { self.shutDown(Self.describe(error)); self.connection?.cancel(); return }
            if isComplete { self.shutDown("The amplifier closed the connection"); self.connection?.cancel(); return }
            self.receive()
        }
    }

    private func parse() throws {
        while buffer.count >= 10 {
            guard buffer[0] == 0x3B else { throw OCAError.badReply("lost sync") }
            var r = Reader(buffer, at: 3)
            let pduSize = Int(try r.u32())
            let total = 1 + pduSize
            guard pduSize >= 9 else { throw OCAError.badReply("short message") }
            guard buffer.count >= total else { return }
            let type = try r.u8()
            let count = Int(try r.u16())
            if type == 3 {          // responses
                for _ in 0..<count {
                    let start = r.pos
                    let size = Int(try r.u32())
                    let handle = try r.u32()
                    let status = try r.u8()
                    _ = try r.u8()  // parameter count
                    guard size >= 10, start + size <= total else { throw OCAError.badReply("bad response size") }
                    let params = Array(buffer[r.pos..<(start + size)])
                    r.pos = start + size
                    if let reply = pending.removeValue(forKey: handle) {
                        reply(status == 0 ? .success(params) : .failure(OCAError.status(status)))
                    }
                }
            }
            // Keep-alives (4) and notifications (2, 5) need nothing from us.
            buffer.removeFirst(total)
        }
    }
}

// MARK: - OCA methods used here

struct OCAMember {
    let ono: UInt32
    let classID: [UInt16]
    var isBlock: Bool { classID.starts(with: [1, 1, 3]) }
}

extension OCAConnection {
    static let rootBlock: UInt32 = 100
    static let deviceManager: UInt32 = 1

    /// OcaBlock.GetMembers (3.5).
    func members(of block: UInt32) async throws -> [OCAMember] {
        var r = Reader(try await call(block, 3, 5))
        let n = Int(try r.u16())
        var out: [OCAMember] = []
        for _ in 0..<n {
            let ono = try r.u32()
            let idCount = Int(try r.u16())
            var id: [UInt16] = []
            for _ in 0..<idCount { id.append(try r.u16()) }
            _ = try r.u16()   // class version
            out.append(OCAMember(ono: ono, classID: id))
        }
        return out
    }

    /// OcaRoot.GetRole (1.5).
    func role(of ono: UInt32) async throws -> String {
        var r = Reader(try await call(ono, 1, 5))
        return try r.string()
    }

    /// Walks the role path ("Settings_Box/Settings_PwrOn") from the root block and returns the object number.
    func find(rolePath: String) async throws -> UInt32 {
        var block = Self.rootBlock
        let parts = rolePath.split(separator: "/").map(String.init)
        for (i, part) in parts.enumerated() {
            var found: OCAMember?
            for m in try await members(of: block) where try await role(of: m.ono) == part {
                found = m; break
            }
            guard let f = found else { throw OCAError.roleNotFound(rolePath) }
            if i == parts.count - 1 { return f.ono }
            guard f.isBlock else { throw OCAError.roleNotFound(rolePath) }
            block = f.ono
        }
        throw OCAError.roleNotFound(rolePath)
    }

    /// OcaSwitch.GetPosition (4.1): position, minimum, maximum.
    func switchPosition(_ ono: UInt32) async throws -> UInt16 {
        var r = Reader(try await call(ono, 4, 1))
        return try r.u16()
    }

    /// OcaSwitch.SetPosition (4.2).
    func setSwitchPosition(_ ono: UInt32, _ position: UInt16) async throws {
        var b = Bytes()
        b.u16(position)
        _ = try await call(ono, 4, 2, params: b.bytes, paramCount: 1)
    }

    /// OcaDeviceManager.GetDeviceName (3.4).
    func deviceName() async throws -> String {
        var r = Reader(try await call(Self.deviceManager, 3, 4))
        return try r.string()
    }

    /// OcaDeviceManager.GetModelDescription (3.6): manufacturer, name, version.
    func modelDescription() async throws -> (manufacturer: String, name: String, version: String) {
        var r = Reader(try await call(Self.deviceManager, 3, 6))
        return (try r.string(), try r.string(), try r.string())
    }
}

// MARK: - Byte helpers

struct Bytes {
    var bytes: [UInt8] = []
    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: UInt16) { bytes += [UInt8(v >> 8), UInt8(v & 0xFF)] }
    mutating func u32(_ v: UInt32) { bytes += [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    mutating func append(_ b: [UInt8]) { bytes += b }
}

struct Reader {
    let b: [UInt8]
    var pos: Int
    init(_ b: [UInt8], at pos: Int = 0) { self.b = b; self.pos = pos }

    private mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
        guard pos + n <= b.count else { throw OCAError.badReply("reply too short") }
        defer { pos += n }
        return b[pos..<(pos + n)]
    }
    mutating func u8() throws -> UInt8 { try take(1).first! }
    mutating func u16() throws -> UInt16 { try take(2).reduce(0) { $0 << 8 | UInt16($1) } }
    mutating func u32() throws -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }

    /// OcaString: a count of Unicode code points, then UTF-8.
    mutating func string() throws -> String {
        let codePoints = Int(try u16())
        var end = pos
        for _ in 0..<codePoints {
            guard end < b.count else { throw OCAError.badReply("string too short") }
            let lead = b[end]
            end += lead < 0x80 ? 1 : lead < 0xE0 ? 2 : lead < 0xF0 ? 3 : 4
        }
        let s = String(decoding: try take(end - pos), as: UTF8.self)
        return s
    }
}
