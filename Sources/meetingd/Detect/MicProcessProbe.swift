import CoreAudio
import AppKit

struct MicUser: Hashable {
    let pid: pid_t
    let bundleID: String
}

/// Which processes are capturing audio input right now. Per-process, so our own
/// recording (P1) never keeps a meeting "alive" — we exclude our own PID.
enum MicProcessProbe {
    static func users() -> [MicUser] {
        let me = getpid()
        return all().filter { $0.input && $0.pid != me }.map { MicUser(pid: $0.pid, bundleID: $0.bundleID) }
    }

    /// Every audio process object with its input/output flags.
    static func all() -> [(bundleID: String, pid: pid_t, input: Bool, output: Bool)] {
        processObjects().map { obj in
            let pid = readPID(obj) ?? -1
            let bid = readString(obj, kAudioProcessPropertyBundleID)
                ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                ?? "pid:\(pid)"
            return (bid, pid,
                    readUInt32(obj, kAudioProcessPropertyIsRunningInput) == 1,
                    readUInt32(obj, kAudioProcessPropertyIsRunningOutput) == 1)
        }
    }

    private static func addr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func processObjects() -> [AudioObjectID] {
        var a = addr(kAudioHardwarePropertyProcessObjectList)
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func readUInt32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32? {
        var a = addr(sel)
        var v: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr ? v : nil
    }

    private static func readPID(_ obj: AudioObjectID) -> pid_t? {
        var a = addr(kAudioProcessPropertyPID)
        var v: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr ? v : nil
    }

    private static func readString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = addr(sel)
        var v: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr,
              let s = v?.takeRetainedValue() as String?, !s.isEmpty else { return nil }
        return s
    }
}
