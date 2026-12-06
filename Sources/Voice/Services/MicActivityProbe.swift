// MicActivityProbe.swift
// Thin wrapper around CoreAudio's `kAudioDevicePropertyDeviceIsRunningSomewhere`
// to check whether any process on the system is actively using the default
// input device. This is a system-wide signal — it does NOT tell us which
// process, just that *something* is reading the mic.

import Foundation
import CoreAudio
import AppKit
import Darwin

enum MicActivityProbe {

    /// Returns true iff the default input device's IOProc is running somewhere
    /// in the system (i.e., some process has it open and is reading samples).
    /// Returns false if the device can't be queried.
    static func isDefaultInputInUse() -> Bool {
        guard let deviceID = defaultInputDeviceID() else { return false }
        return isDeviceRunningSomewhere(deviceID)
    }

    /// One process that is reading audio input right now.
    struct InputUser: Equatable {
        let pid: pid_t
        let bundleID: String
    }

    /// Which processes are reading the microphone right now (macOS 14.2+ Core Audio process objects), Flow excluded.
    /// Nil when the system cannot tell us (older macOS or a Core Audio error), so callers can fall back.
    static func inputUsers() -> [InputUser]? {
        guard #available(macOS 14.2, *) else { return nil }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return nil }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &objects) == noErr else { return nil }
        let own = ProcessInfo.processInfo.processIdentifier
        var users: [InputUser] = []
        for object in objects {
            var running: UInt32 = 0
            var rsize = UInt32(MemoryLayout<UInt32>.size)
            var raddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                                   mScope: kAudioObjectPropertyScopeGlobal,
                                                   mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(object, &raddr, 0, nil, &rsize, &running) == noErr, running != 0 else { continue }
            var pid: pid_t = 0
            var psize = UInt32(MemoryLayout<pid_t>.size)
            var paddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                                                   mScope: kAudioObjectPropertyScopeGlobal,
                                                   mElement: kAudioObjectPropertyElementMain)
            _ = AudioObjectGetPropertyData(object, &paddr, 0, nil, &psize, &pid)
            guard pid != own else { continue }
            var bundle: Unmanaged<CFString>?
            var bsize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var baddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                                   mScope: kAudioObjectPropertyScopeGlobal,
                                                   mElement: kAudioObjectPropertyElementMain)
            var id = ""
            if AudioObjectGetPropertyData(object, &baddr, 0, nil, &bsize, &bundle) == noErr, let bundle {
                id = bundle.takeRetainedValue() as String
            }
            // Helper processes (browser renderers, Zoom's audio host) often report no bundle; ask their app.
            if id.isEmpty, let app = NSRunningApplication(processIdentifier: pid), let b = app.bundleIdentifier { id = b }
            if id.isEmpty, let owner = responsibleBundle(pid: pid) { id = owner }
            if !id.isEmpty { users.append(InputUser(pid: pid, bundleID: id)) }
        }
        return users
    }

    /// The app bundle a helper process lives in, from its executable path (…/Foo.app/Contents/…).
    private static func responsibleBundle(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = String(cString: buffer)
        guard let range = path.range(of: ".app/") else { return nil }
        let appPath = String(path[..<range.lowerBound]) + ".app"
        return Bundle(path: appPath)?.bundleIdentifier
    }

    // MARK: - Internals

    private static func defaultInputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != 0 else { return nil }
        return deviceID
    }

    private static func isDeviceRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            deviceID,
            &addr,
            0,
            nil,
            &size,
            &running
        )
        guard status == noErr else { return false }
        return running != 0
    }
}
