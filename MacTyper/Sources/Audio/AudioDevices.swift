import Foundation
import CoreAudio

struct AudioInputDevice: Identifiable, Equatable {
    let uid: String
    let name: String
    var id: String { uid }
}

/// CoreAudio HAL queries for input-capable devices. Devices are identified
/// persistently by UID (AudioDeviceIDs are not stable across replugs/reboots).
enum AudioDevices {
    /// All devices with at least one input channel, in HAL order.
    static func inputDevices() -> [AudioInputDevice] {
        deviceIDs().compactMap { id -> AudioInputDevice? in
            guard inputChannelCount(id) > 0,
                  let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, kAudioObjectPropertyName) else { return nil }
            return AudioInputDevice(uid: uid, name: name)
        }
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        deviceIDs().first { stringProperty($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    static func name(for id: AudioDeviceID) -> String? {
        stringProperty(id, kAudioObjectPropertyName)
    }

    static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                             &address, 0, nil, &size, &id)
        return err == noErr && id != kAudioObjectUnknown ? id : nil
    }

    /// Raise every settable input-volume control of `id` (the master
    /// element and/or per-channel elements) to maximum. Returns the previous
    /// scalar of each control that was actually changed, keyed by element;
    /// empty when the device has no software gain (e.g. an audio interface
    /// with hardware knobs) or is already at maximum.
    ///
    /// Apps with "automatically adjust microphone volume" (Zoom, Meet in
    /// Chrome) quietly lower this system-wide; on a webcam mic the control
    /// is real pre-converter gain (MX Brio: 18…54 dB), so a lowered value
    /// costs signal the model never gets back.
    @discardableResult
    static func maximizeInputVolume(_ id: AudioDeviceID) -> [UInt32: Float32] {
        var changed: [UInt32: Float32] = [:]
        for element in UInt32(0)...UInt32(max(0, inputChannelCount(id))) {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: element)
            guard AudioObjectHasProperty(id, &address) else { continue }
            var settable: DarwinBoolean = false
            guard AudioObjectIsPropertySettable(id, &address, &settable) == noErr, settable.boolValue else { continue }
            var current: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &current) == noErr,
                  current < 0.999 else { continue }
            var maximum: Float32 = 1.0
            if AudioObjectSetPropertyData(id, &address, 0, nil, size, &maximum) == noErr {
                changed[element] = current
            }
        }
        return changed
    }

    /// Fires `handler` on the main queue whenever the device list or the
    /// system default input device changes. Listeners live for the process
    /// lifetime (this is a menu-bar app — nothing ever unregisters).
    static func addDevicesChangedListener(_ handler: @escaping () -> Void) {
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, .main) { _, _ in
                handler()
            }
        }
    }

    /// A set of property listeners on one device; `cancel()` unregisters them.
    final class Observation {
        private let id: AudioDeviceID
        private var addresses: [AudioObjectPropertyAddress]
        private let queue: DispatchQueue
        private let block: AudioObjectPropertyListenerBlock

        fileprivate init(id: AudioDeviceID, addresses: [AudioObjectPropertyAddress],
                         queue: DispatchQueue, block: @escaping AudioObjectPropertyListenerBlock) {
            self.id = id; self.addresses = addresses; self.queue = queue; self.block = block
            for var address in addresses {
                AudioObjectAddPropertyListenerBlock(id, &address, queue, block)
            }
        }

        func cancel() {
            for var address in addresses {
                AudioObjectRemovePropertyListenerBlock(id, &address, queue, block)
            }
            addresses = []
        }

        deinit { cancel() }
    }

    /// Fires `handler` on `queue` whenever one of the given properties of
    /// `device` changes. `selectors` are watched in the global scope,
    /// `inputSelectors` in the input scope.
    static func observe(_ device: AudioDeviceID,
                        selectors: [AudioObjectPropertySelector],
                        inputSelectors: [AudioObjectPropertySelector] = [],
                        on queue: DispatchQueue,
                        handler: @escaping () -> Void) -> Observation {
        let addresses = selectors.map {
            AudioObjectPropertyAddress(mSelector: $0, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
        } + inputSelectors.map {
            AudioObjectPropertyAddress(mSelector: $0, mScope: kAudioObjectPropertyScopeInput,
                                       mElement: kAudioObjectPropertyElementMain)
        }
        return Observation(id: device, addresses: addresses, queue: queue) { _, _ in handler() }
    }

    /// `frames` clamped to the device's supported I/O buffer range
    /// (unchanged when the range cannot be read).
    static func clampBufferFrameSize(_ frames: UInt32, for id: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var range = AudioValueRange()
        var size = UInt32(MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &range) == noErr,
              range.mMaximum >= range.mMinimum, range.mMinimum >= 0 else { return frames }
        return UInt32(min(max(Double(frames), range.mMinimum), range.mMaximum))
    }

    // MARK: - HAL plumbing

    private static func deviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                             &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                         &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func inputChannelCount(_ id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                      alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, buffer) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(buffer.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ id: AudioDeviceID,
                                       _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: CFString? = nil
        var size = UInt32(MemoryLayout<CFString?>.size)
        let err = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        guard err == noErr, let value else { return nil }
        return value as String
    }
}
