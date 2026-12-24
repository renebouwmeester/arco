// The Mac's audio devices, as far as Arco needs them: find the Arco output (by its UID), make it — or the previous
// output — the system's default output (the Music app follows the default), and set its sample rate.
import CoreAudio
import Foundation

enum AudioDevices {
    static let arcoUID = "nl.renebouwmeester.arco.device"

    /// The Arco device, if the driver is installed.
    static var arco: AudioDeviceID? { device(uid: arcoUID) }

    /// The Arco driver's own property 'only' (AR9, see ArcoDriver.c): the bundle IDs that may be heard, commas between; empty is
    /// everyone. A driver from before 1.1 doesn't have it.
    private static var onlyAddress: AudioObjectPropertyAddress {
        .init(mSelector: 0x6F6E_6C79, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
    static var canKeepOthersOut: Bool {
        guard let arco else { return false }
        var address = onlyAddress
        return AudioObjectHasProperty(arco, &address)
    }
    /// What the driver says afterwards; nil when it can't.
    @discardableResult
    static func letHear(only ids: [String]) -> String? {
        guard canKeepOthersOut, let arco else { return nil }
        var address = onlyAddress
        let list = ids.joined(separator: ",") as CFString
        let took = withUnsafePointer(to: Unmanaged.passUnretained(list)) {
            AudioObjectSetPropertyData(arco, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>>.size), $0)
        }
        guard took == noErr else { return nil }
        var now: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(arco, &address, 0, nil, &size, &now) == noErr else { return nil }
        return now?.takeRetainedValue() as String?
    }

    static func device(uid: String) -> AudioDeviceID? {
        var cfUID = uid as CFString
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = withUnsafeMutablePointer(to: &cfUID) { pointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), pointer, &size, &id)
        }
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    static func uid(of device: AudioDeviceID) -> String? {
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }

    /// The Mac's own output (built-in speakers or headphone jack) — where the sound goes back to when Arco doesn't know
    /// the previous output (macOS can make a freshly installed Arco the default by itself).
    static var builtInOutput: AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return nil }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else { return nil }
        return devices.first { device in
            var transport: UInt32 = 0
            var tsize = UInt32(MemoryLayout<UInt32>.size)
            var t = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(device, &t, 0, nil, &tsize, &transport) == noErr,
                  transport == kAudioDeviceTransportTypeBuiltIn else { return false }
            var o = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                               mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var osize: UInt32 = 0
            return AudioObjectGetPropertyDataSize(device, &o, 0, nil, &osize) == noErr && osize > 0
        }
    }

    /// This Mac's outputs (21 Oct 2026, "This Mac" — Arco as the clock for a local DAC): every device with output streams,
    /// except Arco's own.
    struct LocalOutput: Identifiable, Equatable { let id: String; let name: String }
    static var outputs: [LocalOutput] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else { return [] }
        return devices.compactMap { device in
            var o = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                               mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var osize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(device, &o, 0, nil, &osize) == noErr, osize > 0,
                  let uid = uid(of: device), uid != arcoUID else { return nil }
            var name: Unmanaged<CFString>?
            var nsize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var n = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(device, &n, 0, nil, &nsize, &name) == noErr, let name else { return nil }
            let text = name.takeRetainedValue() as String
            // Not Basso's own virtual device (René's Macs) — Arco's is out by its UID above.
            guard !text.hasPrefix("Basso") else { return nil }
            // Not a Multi-Output or Aggregate Device (22 Oct 2026, a tester's "Multiausgangsgerät"): several devices at once,
            // and no clock of its own for Arco to set per track.
            var t = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var transport: UInt32 = 0
            var tsize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(device, &t, 0, nil, &tsize, &transport) == noErr,
               transport == kAudioDeviceTransportTypeAggregate || transport == kAudioDeviceTransportTypeAutoAggregate { return nil }
            return LocalOutput(id: uid, name: text)
        }
    }

    static var defaultOutput: AudioDeviceID? {
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return id
    }

    @discardableResult
    static func setDefaultOutput(_ device: AudioDeviceID) -> Bool {
        var id = device
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &id) == noErr
    }

    static func sampleRate(of device: AudioDeviceID) -> Double? {
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr else { return nil }
        return rate
    }

    /// Calls `change` (on the main queue) whenever the device's nominal sample rate changes. Returns a token to stop.
    static func watchSampleRate(of device: AudioDeviceID, _ change: @escaping (Double) -> Void) -> AudioObjectPropertyListenerBlock {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            if let rate = sampleRate(of: device) { change(rate) }
        }
        AudioObjectAddPropertyListenerBlock(device, &address, DispatchQueue.main, block)
        return block
    }

    static func stopWatchingSampleRate(of device: AudioDeviceID, _ block: @escaping AudioObjectPropertyListenerBlock) {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(device, &address, DispatchQueue.main, block)
    }

    /// The rates the device offers (each range's own value; the Arco driver offers single rates).
    static func availableRates(of device: AudioDeviceID) -> [Double] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &ranges) == noErr else { return [] }
        return ranges.map(\.mMaximum).sorted()
    }

    /// The rate to use for `wish`: itself when offered, else the highest offered below it, else the lowest offered.
    static func bestRate(_ wish: Double, of device: AudioDeviceID) -> Double {
        let rates = availableRates(of: device)
        guard !rates.isEmpty, !rates.contains(wish) else { return wish }
        return rates.last { $0 < wish } ?? rates[0]
    }

    @discardableResult
    static func setSampleRate(_ rate: Double, of device: AudioDeviceID) -> Bool {
        var value = Float64(rate)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float64>.size), &value) == noErr
    }
}
