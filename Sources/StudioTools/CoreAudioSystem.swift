import AudioToolbox
import CoreAudio
import Foundation
import StudioToolsCore

/// Core Audio implementation of `AudioSystem`. Read methods never mutate.
final class CoreAudioSystem: AudioSystem {
    private let system = AudioObjectID(kAudioObjectSystemObject)

    // MARK: Generic property helpers

    private func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    private func get<T: BitwiseCopyable>(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var a = addr
        guard AudioObjectHasProperty(id, &a) else { return nil }
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr ? value : nil
    }

    private func set<T: BitwiseCopyable>(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ value: T, _ what: String) throws {
        var a = addr
        var v = value
        let status = AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v)
        guard status == noErr else { throw AudioSystemError.status(what, status) }
    }

    private func settable(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
        var a = addr
        var s: DarwinBoolean = false
        return AudioObjectHasProperty(id, &a) && AudioObjectIsPropertySettable(id, &a, &s) == noErr && s.boolValue
    }

    private func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr, let s = value else { return nil }
        return s.takeRetainedValue() as String
    }

    private func deviceIDs() -> [AudioObjectID] {
        var a = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    func deviceID(uid: String) -> AudioObjectID? {
        // Resolve the current ID directly. Core Audio can reuse IDs after a reconnect.
        var property = address(kAudioHardwarePropertyTranslateUIDToDevice)
        let key = uid as CFString
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: key) { pointer in
            AudioObjectGetPropertyData(system, &property, UInt32(MemoryLayout<CFString>.size), pointer, &size, &id)
        }
        if status != noErr { return deviceIDs().first { string($0, kAudioDevicePropertyDeviceUID) == uid } }
        return id == kAudioObjectUnknown ? nil : id
    }

    func outputChannelCount(_ id: AudioObjectID) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func channelLabels(_ id: AudioObjectID) -> [UInt32] {
        var a = address(kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectHasProperty(id, &a), AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioChannelLayout>.size) else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return [] }
        let layout = raw.assumingMemoryBound(to: AudioChannelLayout.self)
        let count = Int(layout.pointee.mNumberChannelDescriptions)
        let offset = MemoryLayout<AudioChannelLayout>.offset(of: \AudioChannelLayout.mChannelDescriptions)!
        guard offset + count * MemoryLayout<AudioChannelDescription>.stride <= Int(size) else { return [] }
        let descriptions = (raw + offset).assumingMemoryBound(to: AudioChannelDescription.self)
        return (0..<count).map { descriptions[$0].mChannelLabel }
    }

    // MARK: AudioSystem

    func microphones() -> [(uid: String, name: String)] {
        deviceIDs().compactMap { id in
            guard let uid = string(id, kAudioDevicePropertyDeviceUID),
                  !uid.hasPrefix(TapFanOutEngine.engineUID),
                  HAL.channels(id, kAudioObjectPropertyScopeInput) > 0,
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            return (uid, name)
        }
    }

    func outputs() -> [AudioOutputInfo] {
        deviceIDs().compactMap { id in
            let channels = outputChannelCount(id)
            guard channels > 0, let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            // StudioTools' private engine devices are internal plumbing, not outputs.
            guard !uid.hasPrefix(TapFanOutEngine.engineUID) else { return nil }
            let cls: AudioClassID = get(id, address(kAudioObjectPropertyClass), 0) ?? 0
            let stereo: (UInt32, UInt32)? = get(id, address(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput), (0, 0))
            return AudioOutputInfo(
                uid: uid,
                name: string(id, kAudioObjectPropertyName) ?? uid,
                outputChannels: channels,
                channelLabels: channelLabels(id),
                preferredStereo: stereo.map { (Int($0.0), Int($0.1)) },
                isAggregate: cls == kAudioAggregateDeviceClassID,
                hasVolume: settable(id, address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput)),
                hasMute: settable(id, address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput))
            )
        }
    }

    func defaultOutputUID() -> String? {
        guard let id: AudioObjectID = get(system, address(kAudioHardwarePropertyDefaultOutputDevice), 0), id != 0 else { return nil }
        return string(id, kAudioDevicePropertyDeviceUID)
    }

    func setDefaultOutput(uid: String) throws {
        guard let id = deviceID(uid: uid) else { throw AudioSystemError.deviceMissing(uid) }
        try set(system, address(kAudioHardwarePropertyDefaultOutputDevice), id, "Selecting output")
    }

    func volume(uid: String) -> Double? {
        guard let id = deviceID(uid: uid) else { return nil }
        let v: Float32? = get(id, address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput), 0)
        return v.map(Double.init)
    }

    func setVolume(_ value: Double, uid: String) throws {
        guard let id = deviceID(uid: uid) else { throw AudioSystemError.deviceMissing(uid) }
        try set(id, address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput), Float32(value), "Setting volume")
    }

    func volumeDecibels(scalar: Double, uid: String) -> Double? {
        guard let id = deviceID(uid: uid) else { return nil }
        let v: Float32? = get(id, address(kAudioDevicePropertyVolumeScalarToDecibels, kAudioObjectPropertyScopeOutput), Float32(scalar))
        return v.map(Double.init).flatMap { $0.isFinite ? $0 : nil }
    }

    func volumeScalar(decibels: Double, uid: String) -> Double? {
        guard let id = deviceID(uid: uid) else { return nil }
        let v: Float32? = get(id, address(kAudioDevicePropertyVolumeDecibelsToScalar, kAudioObjectPropertyScopeOutput), Float32(decibels))
        return v.map(Double.init).flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
    }

    func isMuted(uid: String) -> Bool? {
        guard let id = deviceID(uid: uid) else { return nil }
        let v: UInt32? = get(id, address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput), 0)
        return v.map { $0 != 0 }
    }

    func setMuted(_ muted: Bool, uid: String) throws {
        guard let id = deviceID(uid: uid) else { throw AudioSystemError.deviceMissing(uid) }
        try set(id, address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput), UInt32(muted ? 1 : 0), "Setting mute")
    }

    func aggregateExists(uid: String) -> Bool { deviceID(uid: uid) != nil }

    func aggregateSubdevices(uid: String) -> [String]? {
        guard let id = deviceID(uid: uid) else { return nil }
        var a = address(kAudioAggregateDevicePropertyFullSubDeviceList)
        var value: Unmanaged<CFArray>?
        var size = UInt32(MemoryLayout<Unmanaged<CFArray>?>.size)
        guard AudioObjectHasProperty(id, &a), AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr, let arr = value else { return nil }
        return arr.takeUnretainedValue() as? [String]
    }

    func createAggregate(_ plan: AggregatePlan) throws {
        let subdevices: [[String: Any]] = plan.subdevices.map {
            [kAudioSubDeviceUIDKey: $0.uid, kAudioSubDeviceDriftCompensationKey: $0.driftCompensation ? 1 : 0]
        }
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: AggregatePlan.name,
            kAudioAggregateDeviceUIDKey: AggregatePlan.uid,
            kAudioAggregateDeviceSubDeviceListKey: subdevices,
            kAudioAggregateDeviceMainSubDeviceKey: plan.clockUID,
            kAudioAggregateDeviceClockDeviceKey: plan.clockUID,
            kAudioAggregateDeviceIsPrivateKey: 0,
            // 0 = concatenate subdevice channels (8 + 8 = 16 here), which is what the
            // plan's channel offsets assume. The SDK header's wording ("all fed the same
            // data") reads ambiguously; a runtime probe on macOS confirmed 0 gives one
            // [8, 8] stream layout and 1 gives a mirrored 2-channel multi-output device.
            // createAggregate verifies the resulting layout either way.
            kAudioAggregateDeviceIsStackedKey: 0,
        ]
        var id: AudioObjectID = 0
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &id)
        guard status == noErr else { throw AudioSystemError.status("Creating the stereo pair", status) }
        // The HAL publishes subdevice streams asynchronously.
        let deadline = Date().addingTimeInterval(3)
        while outputChannelCount(id) < plan.totalOutputChannels && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let channels = outputChannelCount(id)
        let order = aggregateSubdevices(uid: AggregatePlan.uid)
        let expected = plan.subdevices.map(\.uid)
        guard channels == plan.totalOutputChannels, order == expected else {
            let problem = "The new stereo pair has \(channels) channels (expected \(plan.totalOutputChannels))" +
                (order == expected ? "." : " and its speakers are out of order.")
            do { try destroyAggregate(uid: AggregatePlan.uid) } catch {
                throw AudioSystemError.verification("\(problem) Removing it also failed: \(error)")
            }
            throw AudioSystemError.verification(problem + " It was removed.")
        }
    }

    func destroyAggregate(uid: String) throws {
        guard uid == AggregatePlan.uid else { return }
        guard let id = deviceID(uid: uid) else { return }
        let status = AudioHardwareDestroyAggregateDevice(id)
        guard status == noErr else { throw AudioSystemError.status("Removing the stereo pair", status) }
        // The device list updates asynchronously; wait so callers don't see a stale device.
        let deadline = Date().addingTimeInterval(2)
        while deviceID(uid: uid) != nil {
            guard Date() < deadline else { throw AudioSystemError.timeout("the stereo pair to be removed") }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    func stereoChannels(uid: String) -> (Int, Int)? {
        guard let id = deviceID(uid: uid),
              let v: (UInt32, UInt32) = get(id, address(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput), (0, 0)) else { return nil }
        return (Int(v.0), Int(v.1))
    }

    func setStereoChannels(_ channels: (Int, Int), uid: String) throws {
        guard uid == AggregatePlan.uid else { return }
        guard let id = deviceID(uid: uid) else { throw AudioSystemError.deviceMissing(uid) }
        try set(id, address(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput), (UInt32(channels.0), UInt32(channels.1)), "Mapping stereo channels")
    }

    // MARK: Change notifications

    /// Calls `handler` on the main queue when devices or the default output change.
    func observeChanges(_ handler: @escaping () -> Void) {
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var a = address(selector)
            AudioObjectAddPropertyListenerBlock(system, &a, DispatchQueue.main) { _, _ in handler() }
        }
    }

    private var levelListener: (device: AudioObjectID, block: AudioObjectPropertyListenerBlock)?

    func stopObservingLevels() {
        guard let old = levelListener else { return }
        for selector in [kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute] {
            var a = address(selector, kAudioObjectPropertyScopeOutput)
            AudioObjectRemovePropertyListenerBlock(old.device, &a, DispatchQueue.main, old.block)
        }
        levelListener = nil
    }

    /// Calls `handler` on the main queue when `uid`'s output volume or mute changes
    /// (Control Center, keyboard keys, other apps). Call again after device changes:
    /// it moves the listener to the device's current object and is a no-op otherwise.
    func observeLevels(uid: String, _ handler: @escaping () -> Void) {
        let id = deviceID(uid: uid) ?? 0
        if levelListener?.device == id { return }
        let selectors = [kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute]
        stopObservingLevels()
        guard id != 0 else { return }
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        for sel in selectors {
            var a = address(sel, kAudioObjectPropertyScopeOutput)
            AudioObjectAddPropertyListenerBlock(id, &a, DispatchQueue.main, block)
        }
        levelListener = (id, block)
    }

    func nominalSampleRate(_ id: AudioObjectID) -> Double {
        let v: Float64? = get(id, address(kAudioDevicePropertyNominalSampleRate), 0)
        return v ?? 48_000
    }
}
