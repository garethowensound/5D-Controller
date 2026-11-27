import Accelerate
import CoreAudio
import Foundation

/// An output device the Mac can play to.
struct AudioOutputDevice: Identifiable, Hashable {
    let uid: String
    let name: String
    let channels: Int
    var id: String { uid }
}

/// Watches what the Mac sends to one output device, using a Core Audio process tap (macOS 14.2+) on that
/// device's output: every app's audio to it, after mixing, without changing what's heard. The peak since the
/// last look is kept for the controller to read.
final class AudioMonitor: @unchecked Sendable {
    private(set) var deviceUID: String?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let ioQueue = DispatchQueue(label: "com.garethowensound.5dcontroller.audio", qos: .userInitiated)

    private let lock = NSLock()
    private var peak: Float = 0
    private var lastCallback = Date.distantPast

    var isRunning: Bool { procID != nil }

    /// Highest sample magnitude (0…1+) since the last call, and whether audio callbacks are still arriving.
    func takePeak() -> (peak: Float, flowing: Bool) {
        lock.lock(); defer { lock.unlock() }
        let p = peak
        peak = 0
        return (p, Date().timeIntervalSince(lastCallback) < 2)
    }

    func start(deviceUID uid: String) throws {
        stop()
        guard Self.deviceID(forUID: uid) != nil else { throw MonitorError.deviceMissing }

        let tap = CATapDescription(__excludingProcesses: [], andDeviceUID: uid, withStream: 0)
        tap.uuid = UUID()
        tap.name = "GOS 5D Controller"
        tap.isPrivate = true
        tap.muteBehavior = .unmuted
        var tid = AudioObjectID(kAudioObjectUnknown)
        var err = AudioHardwareCreateProcessTap(tap, &tid)
        guard err == noErr else { throw MonitorError.coreAudio("couldn't create the audio tap", err) }
        tapID = tid

        // Tap only: adding the watched device as a sub-device too left the aggregate stopped with the Digiface.
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "GOS 5D Controller Monitor",
            kAudioAggregateDeviceUIDKey: "com.garethowensound.5dcontroller.monitor." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: tap.uuid.uuidString]],
        ]
        var aid = AudioObjectID(kAudioObjectUnknown)
        err = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aid)
        guard err == noErr else { stop(); throw MonitorError.coreAudio("couldn't create the monitoring device", err) }
        aggregateID = aid

        var pid: AudioDeviceIOProcID?
        err = AudioDeviceCreateIOProcIDWithBlock(&pid, aid, ioQueue) { [weak self] _, input, _, _, _ in
            self?.measure(input)
        }
        guard err == noErr, let pid else { stop(); throw MonitorError.coreAudio("couldn't listen to the device", err) }
        procID = pid
        err = AudioDeviceStart(aid, pid)
        guard err == noErr else { stop(); throw MonitorError.coreAudio("couldn't start listening", err) }
        deviceUID = uid
        lock.lock(); lastCallback = Date(); lock.unlock()
    }

    func stop() {
        if let pid = procID {
            AudioDeviceStop(aggregateID, pid)
            AudioDeviceDestroyIOProcID(aggregateID, pid)
            procID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        deviceUID = nil
    }

    /// The tap delivers 32-bit float samples.
    private func measure(_ input: UnsafePointer<AudioBufferList>) {
        var m: Float = 0
        for buffer in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
            guard let data = buffer.mData else { continue }
            let n = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            guard n > 0 else { continue }
            var b: Float = 0
            vDSP_maxmgv(data.assumingMemoryBound(to: Float.self), 1, &b, vDSP_Length(n))
            if b > m { m = b }
        }
        lock.lock()
        if m > peak { peak = m }
        lastCallback = Date()
        callbacks += 1
        lastBufferCount = Int(input.pointee.mNumberBuffers)
        lock.unlock()
    }

    private var callbacks = 0
    private var lastBufferCount = 0

    /// For the log: what the tap delivers and whether it's running.
    func diagnostics() -> String {
        lock.lock(); let n = callbacks; let buffers = lastBufferCount; lock.unlock()
        var fmt = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let fe = tapID == kAudioObjectUnknown ? -1 : AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &fmt)
        var running: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere
        let re = aggregateID == kAudioObjectUnknown ? -1 : AudioObjectGetPropertyData(aggregateID, &address, 0, nil, &size, &running)
        return "tap \(tapID) format(err \(fe)) \(fmt.mChannelsPerFrame) ch \(Int(fmt.mSampleRate)) Hz flags \(fmt.mFormatFlags); "
            + "aggregate \(aggregateID) running(err \(re)) \(running); callbacks \(n), buffers \(buffers)"
    }

    enum MonitorError: LocalizedError {
        case deviceMissing
        case coreAudio(String, OSStatus)
        var errorDescription: String? {
            switch self {
            case .deviceMissing: return "The audio device isn't connected"
            case .coreAudio(let what, let status):
                // 'nope' / permission: the person hasn't allowed audio recording yet.
                return "Core Audio \(what) (error \(status))"
            }
        }
    }

    // MARK: Devices

    static func outputDevices() -> [AudioOutputDevice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            let channels = outputChannels(id)
            guard channels > 0, let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName),
                  !uid.hasPrefix("com.garethowensound.5dcontroller") else { return nil }
            return AudioOutputDevice(uid: uid, name: name, channels: channels)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Whether any app is playing to (or recording from) the device. An idle device has nothing for the tap.
    static func isRunning(uid: String) -> Bool {
        guard let id = deviceID(forUID: uid) else { return false }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &running) == noErr && running != 0
    }

    static func deviceID(forUID uid: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var cf = uid as CFString
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let err = withUnsafeMutablePointer(to: &cf) { ptr in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), ptr, &size, &id)
        }
        return err == noErr && id != kAudioObjectUnknown ? id : nil
    }

    private static func outputChannels(_ id: AudioObjectID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
