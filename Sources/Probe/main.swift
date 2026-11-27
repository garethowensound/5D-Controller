import Foundation

// ocaprobe — check an amplifier's OCA connection from Terminal.
//   ocaprobe <ip> [--port 50014] [--path Settings_Box/Settings_PwrOn]   read-only: name, model, power switch position
//   ocaprobe <ip> --roots                                                read-only: list the root block's roles
//   ocaprobe <ip> --set 0|1                                              set the power switch position

var args = Array(CommandLine.arguments.dropFirst())
guard let host = args.first, !host.hasPrefix("-") else {
    print("usage: ocaprobe <ip> [--port N] [--path role/path] [--roots] [--set 0|1]")
    exit(2)
}
args.removeFirst()
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let port = UInt16(option("--port") ?? "") ?? 50014
let path = option("--path") ?? "Settings_Box/Settings_PwrOn"
let setTo = option("--set").flatMap(UInt16.init)
let listRoots = args.contains("--roots")

let done = DispatchSemaphore(value: 0)
Task {
    defer { done.signal() }
    let c = OCAConnection(host: host, port: port)
    do {
        try await c.connect()
        print("Connected to \(host):\(port)")
        if let m = try? await c.modelDescription() { print("Model: \(m.manufacturer) \(m.name), firmware \(m.version)") }
        if let n = try? await c.deviceName() { print("Name:  \(n)") }
        if listRoots {
            for m in try await c.members(of: OCAConnection.rootBlock) {
                let role = (try? await c.role(of: m.ono)) ?? "?"
                print(String(format: "  0x%08X  %@  %@", m.ono, m.classID.map(String.init).joined(separator: "."), role))
            }
        }
        let ono = try await c.find(rolePath: path)
        print(String(format: "%@ is object 0x%08X", path, ono))
        print("Position now: \(try await c.switchPosition(ono))")
        if let v = setTo {
            try await c.setSwitchPosition(ono, v)
            print("Set position to \(v)")
            try await Task.sleep(nanoseconds: 1_000_000_000)
            print("Position now: \(try await c.switchPosition(ono))")
        }
        c.close()
    } catch {
        print("Error: \(error.localizedDescription)")
        exit(1)
    }
}
done.wait()
