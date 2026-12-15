import CoreAudio
import Foundation

public struct CAError: Error, CustomStringConvertible {
    public let status: OSStatus
    public let what: String
    public var description: String {
        let s = UInt32(bitPattern: status)
        let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((s >> UInt32($0)) & 0xFF))) }
        let fourcc = chars.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == " ") } ? " '\(String(chars))'" : ""
        return "\(what) failed (OSStatus \(status)\(fourcc))"
    }
}

@inline(__always) func check(_ status: OSStatus, _ what: @autoclosure () -> String) throws {
    if status != noErr { throw CAError(status: status, what: what()) }
}

/// Thin typed wrappers around AudioObjectGet/SetPropertyData.
enum CA {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                     _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: element)
    }

    static func has(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Bool {
        var a = addr(sel, scope)
        return AudioObjectHasProperty(id, &a)
    }

    static func get<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, default value: T) -> T {
        (try? getThrowing(id, sel, scope, initial: value)) ?? value
    }

    static func getThrowing<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, initial: T) throws -> T {
        var a = addr(sel, scope)
        var v = initial
        var size = UInt32(MemoryLayout<T>.size)
        try withUnsafeMutablePointer(to: &v) { p in
            try check(AudioObjectGetPropertyData(id, &a, 0, nil, &size, p), "get property \(sel)")
        }
        return v
    }

    static func getString(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
        var a = addr(sel, scope)
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let st = withUnsafeMutablePointer(to: &ref) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) }
        guard st == noErr, let r = ref else { return nil }
        return r.takeRetainedValue() as String
    }

    static func getArray<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, of: T.Type) -> [T] {
        var a = addr(sel, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        let p = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { p.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, p) == noErr else { return [] }
        let tp = p.bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: tp, count: Int(size) / MemoryLayout<T>.stride))
    }

    static func set<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ value: T) throws {
        var a = addr(sel, scope)
        var v = value
        try check(AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v), "set property \(sel)")
    }

    /// Output (or input) channel count from the stream configuration.
    static func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var a = addr(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func deviceID(forUID uid: String) -> AudioObjectID? {
        for id in getArray(system, kAudioHardwarePropertyDevices, of: AudioObjectID.self) where getString(id, kAudioDevicePropertyDeviceUID) == uid {
            return id
        }
        return nil
    }
}

public func fourCC(_ v: UInt32) -> String {
    String([24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((v >> UInt32($0)) & 0xFF))) })
}
