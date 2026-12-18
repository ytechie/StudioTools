import CoreAudio
import StudioToolsAudioDriver
import StudioToolsCore
import XCTest

/// Hosts the StudioTools Stereo AudioServerPlugIn in this process, the way coreaudiod
/// would: through its CFPlugIn factory and driver interface, with a fake host that
/// records property-change notifications and per-plug-in storage.
private enum FakeHost {
    static var changes: [(AudioObjectID, [AudioObjectPropertySelector])] = []
    static var storage: [String: CFPropertyList] = [:]
    static var writes: [String] = []

    static var interface = AudioServerPlugInHostInterface(
        PropertiesChanged: { _, object, count, addresses in
            FakeHost.changes.append((object, (0..<Int(count)).map { addresses[$0].mSelector }))
            return noErr
        },
        CopyFromStorage: { _, key, out in
            guard let value = FakeHost.storage[key as String] else { out.pointee = nil; return kAudioHardwareUnknownPropertyError }
            out.pointee = Unmanaged.passRetained(value)
            return noErr
        },
        WriteToStorage: { _, key, value in
            FakeHost.storage[key as String] = value
            FakeHost.writes.append(key as String)
            return noErr
        },
        DeleteFromStorage: { _, key in
            FakeHost.storage[key as String] = nil
            return noErr
        },
        RequestDeviceConfigurationChange: { _, _, _, _ in noErr }
    )

    static func reset(storage: [String: CFPropertyList] = [:]) {
        changes = []
        writes = []
        self.storage = storage
    }
}

// The SDK's UUID macros don't import into Swift; same bytes as AudioServerPlugIn.h.
private let kAudioServerPlugInTypeUUID = CFUUIDGetConstantUUIDWithBytes(nil, 0x44, 0x3A, 0xBA, 0xB8, 0xE7, 0xB3, 0x49, 0x1A, 0xB9, 0x85, 0xBE, 0xB9, 0x18, 0x70, 0x30, 0xDB)!
private let kAudioServerPlugInDriverInterfaceUUID = CFUUIDGetConstantUUIDWithBytes(nil, 0xEE, 0xA5, 0x77, 0x3D, 0xCC, 0x43, 0x49, 0xF1, 0x8E, 0x00, 0x8F, 0x96, 0xE7, 0xD2, 0x3B, 0x17)!

final class DriverHostTests: XCTestCase {
    private var driver: AudioServerPlugInDriverRef!
    private var vt: AudioServerPlugInDriverInterface { driver.pointee!.pointee }

    private let device = AudioObjectID(kStudioToolsObjectDevice)
    private let stream = AudioObjectID(kStudioToolsObjectStream)
    private let volume = AudioObjectID(kStudioToolsObjectVolume)
    private let mute = AudioObjectID(kStudioToolsObjectMute)
    private let plugIn = AudioObjectID(kAudioObjectPlugInObject)

    override func setUp() {
        FakeHost.reset()
        initialize()
    }

    private func initialize() {
        let raw = StudioToolsAudio_Create(nil, kAudioServerPlugInTypeUUID)
        driver = raw?.assumingMemoryBound(to: UnsafeMutablePointer<AudioServerPlugInDriverInterface>?.self)
        XCTAssertNotNil(driver)
        let status = withUnsafePointer(to: &FakeHost.interface) { vt.Initialize(driver, $0) }
        XCTAssertEqual(status, noErr)
        FakeHost.changes = []
        FakeHost.writes = []
    }

    // MARK: Property helpers

    private func addr(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private func has(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Bool {
        var a = addr(s, scope)
        return vt.HasProperty(driver, id, 0, &a).boolValue
    }

    private func prop<T>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ initial: T, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, file: StaticString = #filePath, line: UInt = #line) -> T {
        var a = addr(s, scope)
        var size: UInt32 = 0
        XCTAssertEqual(vt.GetPropertyDataSize(driver, id, 0, &a, 0, nil, &size), noErr, file: file, line: line)
        XCTAssertEqual(Int(size), MemoryLayout<T>.size, "size of \(s)", file: file, line: line)
        var value = initial
        var out: UInt32 = 0
        XCTAssertEqual(vt.GetPropertyData(driver, id, 0, &a, 0, nil, UInt32(MemoryLayout<T>.size), &out, &value), noErr, file: file, line: line)
        XCTAssertEqual(out, size, file: file, line: line)
        return value
    }

    private func ids(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var a = addr(s, scope)
        var size: UInt32 = 0
        XCTAssertEqual(vt.GetPropertyDataSize(driver, id, 0, &a, 0, nil, &size), noErr)
        var list = [AudioObjectID](repeating: 0, count: Int(size) / 4)
        var out: UInt32 = 0
        XCTAssertEqual(vt.GetPropertyData(driver, id, 0, &a, 0, nil, size, &out, &list), noErr)
        return Array(list.prefix(Int(out) / 4))
    }

    private func string(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> String {
        var a = addr(s)
        var value: Unmanaged<CFString>?
        var out: UInt32 = 0
        XCTAssertEqual(vt.GetPropertyData(driver, id, 0, &a, 0, nil, UInt32(MemoryLayout<CFString>.size), &out, &value), noErr)
        return value?.takeUnretainedValue() as String? ?? ""
    }

    private func settable(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> Bool {
        var a = addr(s)
        var b: DarwinBoolean = false
        XCTAssertEqual(vt.IsPropertySettable(driver, id, 0, &a, &b), noErr)
        return b.boolValue
    }

    @discardableResult
    private func set<T>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ value: T) -> OSStatus {
        var a = addr(s)
        var v = value
        return vt.SetPropertyData(driver, id, 0, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v)
    }

    private var scalar: Float32 { prop(volume, kAudioLevelControlPropertyScalarValue, Float32(-1)) }
    private var decibels: Float32 { prop(volume, kAudioLevelControlPropertyDecibelValue, Float32(1)) }
    private var muted: UInt32 { prop(mute, kAudioBooleanControlPropertyValue, UInt32(9)) }

    // MARK: Discovery and enumeration

    func testFactoryAndInterface() {
        XCTAssertNil(StudioToolsAudio_Create(nil, kAudioServerPlugInDriverInterfaceUUID), "Only the plug-in type is created")
        var iface: LPVOID?
        let uuid = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID)
        XCTAssertEqual(vt.QueryInterface(UnsafeMutableRawPointer(driver), uuid, &iface), S_OK)
        XCTAssertEqual(iface, UnsafeMutableRawPointer(driver))
        _ = vt.Release(UnsafeMutableRawPointer(driver))
        let other = CFUUIDGetUUIDBytes(CFUUIDCreateFromString(nil, "00000000-0000-0000-0000-000000000001" as CFString))
        XCTAssertEqual(vt.QueryInterface(UnsafeMutableRawPointer(driver), other, &iface), HRESULT(bitPattern: 0x8000_0004))
    }

    func testPlugInPublishesExactlyOneDevice() {
        XCTAssertEqual(prop(plugIn, kAudioObjectPropertyClass, AudioClassID(0)), kAudioPlugInClassID)
        XCTAssertEqual(ids(plugIn, kAudioPlugInPropertyDeviceList), [device])
        XCTAssertEqual(ids(plugIn, kAudioObjectPropertyOwnedObjects), [device])

        for (uid, expected) in [(STUDIOTOOLS_DEVICE_UID as CFString, device), ("other" as CFString, AudioObjectID(kAudioObjectUnknown))] {
            var a = addr(kAudioPlugInPropertyTranslateUIDToDevice)
            var q: CFString = uid
            var out: AudioObjectID = 99
            var size: UInt32 = 0
            XCTAssertEqual(vt.GetPropertyData(driver, plugIn, 0, &a, UInt32(MemoryLayout<CFString>.size), &q, 4, &size, &out), noErr)
            XCTAssertEqual(out, expected)
        }
    }

    func testDeviceIsOutputOnlyStereoWithVolumeAndMute() {
        XCTAssertEqual(prop(device, kAudioObjectPropertyClass, AudioClassID(0)), kAudioDeviceClassID)
        XCTAssertEqual(string(device, kAudioObjectPropertyName), "StudioTools Stereo")
        XCTAssertEqual(string(device, kAudioDevicePropertyDeviceUID), "local.StudioTools.VirtualOutput")
        XCTAssertEqual(prop(device, kAudioDevicePropertyTransportType, UInt32(0)), kAudioDeviceTransportTypeVirtual)
        XCTAssertEqual(prop(device, kAudioDevicePropertyDeviceCanBeDefaultDevice, UInt32(0), scope: kAudioObjectPropertyScopeOutput), 1)
        XCTAssertEqual(prop(device, kAudioDevicePropertyDeviceCanBeDefaultDevice, UInt32(1), scope: kAudioObjectPropertyScopeInput), 0)
        XCTAssertEqual(prop(device, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, UInt32(1)), 0)
        XCTAssertEqual(prop(device, kAudioDevicePropertyIsHidden, UInt32(1)), 0)
        XCTAssertEqual(prop(device, kAudioDevicePropertyNominalSampleRate, Float64(0)), 48_000)

        XCTAssertEqual(ids(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput), [stream])
        XCTAssertEqual(ids(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput), [], "No input stream: nothing to loop back")
        XCTAssertEqual(ids(device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeInput), [])
        XCTAssertEqual(ids(device, kAudioObjectPropertyControlList), [volume, mute])
        XCTAssertEqual(Set(ids(device, kAudioObjectPropertyOwnedObjects)), [stream, volume, mute])

        var pair: (UInt32, UInt32) = (0, 0)
        pair = prop(device, kAudioDevicePropertyPreferredChannelsForStereo, pair)
        XCTAssertEqual([pair.0, pair.1], [1, 2])

        var a = addr(kAudioDevicePropertyPreferredChannelLayout)
        var size: UInt32 = 0
        XCTAssertEqual(vt.GetPropertyDataSize(driver, device, 0, &a, 0, nil, &size), noErr)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
        defer { raw.deallocate() }
        var out: UInt32 = 0
        XCTAssertEqual(vt.GetPropertyData(driver, device, 0, &a, 0, nil, size, &out, raw), noErr)
        let layout = raw.assumingMemoryBound(to: AudioChannelLayout.self)
        XCTAssertEqual(layout.pointee.mChannelLayoutTag, kAudioChannelLayoutTag_UseChannelDescriptions)
        let count = Int(layout.pointee.mNumberChannelDescriptions)
        let descriptions = raw + MemoryLayout<AudioChannelLayout>.offset(of: \AudioChannelLayout.mChannelDescriptions)!
        let labels = (0..<count).map { descriptions.load(fromByteOffset: $0 * MemoryLayout<AudioChannelDescription>.stride, as: AudioChannelDescription.self).mChannelLabel }
        XCTAssertEqual(labels, [kAudioChannelLabel_Left, kAudioChannelLabel_Right])
    }

    func testStreamIsTwoChannelFloatOutput() {
        XCTAssertEqual(prop(stream, kAudioObjectPropertyClass, AudioClassID(0)), kAudioStreamClassID)
        XCTAssertEqual(prop(stream, kAudioStreamPropertyDirection, UInt32(9)), 0, "0 = output")
        XCTAssertEqual(prop(stream, kAudioStreamPropertyStartingChannel, UInt32(0)), 1)
        let f = prop(stream, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())
        XCTAssertEqual(f.mChannelsPerFrame, 2)
        XCTAssertEqual(f.mSampleRate, 48_000)
        XCTAssertEqual(f.mBitsPerChannel, 32)
        XCTAssertNotEqual(f.mFormatFlags & kAudioFormatFlagIsFloat, 0)
        XCTAssertEqual(prop(stream, kAudioStreamPropertyAvailablePhysicalFormats, AudioStreamRangedDescription()).mFormat.mChannelsPerFrame, 2)
    }

    func testControlsAreStandardMainOutputControls() {
        XCTAssertEqual(prop(volume, kAudioObjectPropertyBaseClass, AudioClassID(0)), kAudioLevelControlClassID)
        XCTAssertEqual(prop(volume, kAudioObjectPropertyClass, AudioClassID(0)), kAudioVolumeControlClassID)
        XCTAssertEqual(prop(mute, kAudioObjectPropertyBaseClass, AudioClassID(0)), kAudioBooleanControlClassID)
        XCTAssertEqual(prop(mute, kAudioObjectPropertyClass, AudioClassID(0)), kAudioMuteControlClassID)
        for c in [volume, mute] {
            XCTAssertEqual(prop(c, kAudioObjectPropertyOwner, AudioObjectID(0)), device)
            XCTAssertEqual(prop(c, kAudioControlPropertyScope, AudioObjectPropertyScope(0)), kAudioObjectPropertyScopeOutput)
            XCTAssertEqual(prop(c, kAudioControlPropertyElement, AudioObjectPropertyElement(9)), kAudioObjectPropertyElementMain)
        }
        let range = prop(volume, kAudioLevelControlPropertyDecibelRange, AudioValueRange())
        XCTAssertEqual(range.mMinimum, -96)
        XCTAssertEqual(range.mMaximum, 0)

        XCTAssertTrue(settable(volume, kAudioLevelControlPropertyScalarValue))
        XCTAssertTrue(settable(volume, kAudioLevelControlPropertyDecibelValue))
        XCTAssertTrue(settable(mute, kAudioBooleanControlPropertyValue))
        XCTAssertFalse(settable(device, kAudioObjectPropertyName))
        XCTAssertFalse(settable(device, kAudioDevicePropertyNominalSampleRate))
        XCTAssertFalse(settable(stream, kAudioStreamPropertyVirtualFormat))
        XCTAssertEqual(set(device, kAudioDevicePropertyNominalSampleRate, Float64(44_100)), kAudioHardwareUnsupportedOperationError)
        XCTAssertFalse(has(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput) && !ids(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).isEmpty)
        XCTAssertFalse(has(AudioObjectID(42), kAudioObjectPropertyClass), "Unknown objects have no properties")
    }

    // MARK: Writes and notifications

    func testDefaultsWhenNothingStored() {
        XCTAssertEqual(scalar, 0.5)
        XCTAssertEqual(muted, 0)
    }

    func testVolumeWriteNotifiesScalarAndDecibelsAndPersists() {
        XCTAssertEqual(set(volume, kAudioLevelControlPropertyScalarValue, Float32(0.25)), noErr)
        XCTAssertEqual(scalar, 0.25)
        XCTAssertEqual(decibels, 40 * log10(0.25), accuracy: 0.001)
        XCTAssertEqual(FakeHost.changes.count, 1)
        XCTAssertEqual(FakeHost.changes[0].0, volume)
        XCTAssertEqual(FakeHost.changes[0].1, [kAudioLevelControlPropertyScalarValue, kAudioLevelControlPropertyDecibelValue])
        XCTAssertEqual((FakeHost.storage["volume"] as? NSNumber)?.floatValue, 0.25)

        FakeHost.changes = []
        XCTAssertEqual(set(volume, kAudioLevelControlPropertyScalarValue, Float32(0.25)), noErr)
        XCTAssertTrue(FakeHost.changes.isEmpty, "Unchanged value: no notification")

        XCTAssertEqual(set(volume, kAudioLevelControlPropertyDecibelValue, Float32(-12)), noErr)
        XCTAssertEqual(decibels, -12, accuracy: 0.001)
        XCTAssertEqual(scalar, pow(10, -12 / 40), accuracy: 0.0001)
        XCTAssertEqual(FakeHost.changes.count, 1)
    }

    func testVolumeIsClampedAndSilentAtZero() {
        set(volume, kAudioLevelControlPropertyScalarValue, Float32(1.7))
        XCTAssertEqual(scalar, 1)
        XCTAssertEqual(decibels, 0)
        set(volume, kAudioLevelControlPropertyScalarValue, Float32(-0.3))
        XCTAssertEqual(scalar, 0)
        XCTAssertEqual(decibels, -96)
        set(volume, kAudioLevelControlPropertyScalarValue, Float32.nan)
        XCTAssertEqual(scalar, 0)
        set(volume, kAudioLevelControlPropertyDecibelValue, Float32(-200))
        XCTAssertEqual(scalar, 0)
        set(volume, kAudioLevelControlPropertyDecibelValue, Float32(+6))
        XCTAssertEqual(scalar, 1, "Never above 0 dB")
    }

    func testConversionsMatchTheAppMixerCurve() {
        for s: Float32 in [0, 0.01, 0.1, 0.25, 0.5, 0.75, 1] {
            var a = addr(kAudioLevelControlPropertyConvertScalarToDecibels)
            var v = s
            var out: UInt32 = 0
            XCTAssertEqual(vt.GetPropertyData(driver, volume, 0, &a, 0, nil, 4, &out, &v), noErr)
            XCTAssertEqual(Double(v), NativeVolume.decibels(scalar: Double(s)), accuracy: 0.001)
            var back = addr(kAudioLevelControlPropertyConvertDecibelsToScalar)
            XCTAssertEqual(vt.GetPropertyData(driver, volume, 0, &back, 0, nil, 4, &out, &v), noErr)
            XCTAssertEqual(v, s < 0.004 ? 0 : s, accuracy: 0.0005)
            // Linear gain the app applies equals the published dB.
            let gain = Double(NativeVolume.gain(scalar: Double(s), muted: false))
            if s > 0.004 { XCTAssertEqual(20 * log10(gain), NativeVolume.decibels(scalar: Double(s)), accuracy: 0.001) } else { XCTAssertLessThan(gain, 0.0001) }
        }
    }

    func testMuteWriteNotifiesAndPersistsThenRestoresOnReload() {
        XCTAssertEqual(set(mute, kAudioBooleanControlPropertyValue, UInt32(1)), noErr)
        XCTAssertEqual(muted, 1)
        XCTAssertEqual(FakeHost.changes.map(\.0), [mute])
        XCTAssertEqual(FakeHost.changes.first?.1, [kAudioBooleanControlPropertyValue])
        set(volume, kAudioLevelControlPropertyScalarValue, Float32(0.3))

        let saved = FakeHost.storage
        FakeHost.reset(storage: saved)
        initialize() // coreaudiod restart
        XCTAssertEqual(muted, 1)
        XCTAssertEqual(scalar, 0.3, accuracy: 0.0001)

        FakeHost.reset(storage: ["volume": "junk" as CFString, "mute": 7 as NSNumber])
        initialize()
        XCTAssertEqual(scalar, 0.5, "Bad stored values fall back to defaults")
        XCTAssertEqual(muted, 0)
    }

    func testBadSizesAndObjectsAreRejected() {
        var a = addr(kAudioLevelControlPropertyScalarValue)
        var tiny: UInt8 = 0
        XCTAssertEqual(vt.SetPropertyData(driver, volume, 0, &a, 0, nil, 1, &tiny), kAudioHardwareBadPropertySizeError)
        var out: UInt32 = 0
        XCTAssertEqual(vt.GetPropertyData(driver, volume, 0, &a, 0, nil, 1, &out, &tiny), kAudioHardwareBadPropertySizeError)
        XCTAssertEqual(vt.GetPropertyData(driver, 77, 0, &a, 0, nil, 4, &out, &tiny), kAudioHardwareBadObjectError)
    }

    // MARK: IO with synthetic input

    func testIODiscardsSamplesAndKeepsTime() {
        XCTAssertEqual(prop(device, kAudioDevicePropertyDeviceIsRunning, UInt32(9)), 0)
        XCTAssertEqual(vt.StartIO(driver, device, 1), noErr)
        XCTAssertEqual(prop(device, kAudioDevicePropertyDeviceIsRunning, UInt32(9)), 1)
        XCTAssertEqual(FakeHost.changes.last?.1, [kAudioDevicePropertyDeviceIsRunning])

        var willDo: DarwinBoolean = false, inPlace: DarwinBoolean = false
        XCTAssertEqual(vt.WillDoIOOperation(driver, device, 1, AudioServerPlugInIOOperation.writeMix.rawValue, &willDo, &inPlace), noErr)
        XCTAssertTrue(willDo.boolValue)
        XCTAssertEqual(vt.WillDoIOOperation(driver, device, 1, AudioServerPlugInIOOperation.readInput.rawValue, &willDo, &inPlace), noErr)
        XCTAssertFalse(willDo.boolValue, "No input: the device can't be used to record what was played")

        var mix: [Float] = (0..<512).flatMap { i in [Float(sin(Double(i) / 9)) * 0.5, i % 64 == 0 ? 1 : 0] }
        let before = mix
        var cycle = AudioServerPlugInIOCycleInfo()
        XCTAssertEqual(vt.DoIOOperation(driver, device, stream, 1, AudioServerPlugInIOOperation.writeMix.rawValue, 512, &cycle, &mix, nil), noErr)
        XCTAssertEqual(mix, before, "Driver doesn't alter or apply gain to the mix")
        XCTAssertEqual(vt.DoIOOperation(driver, device, 99, 1, AudioServerPlugInIOOperation.writeMix.rawValue, 512, &cycle, &mix, nil), kAudioHardwareBadObjectError)

        var t1 = 0.0, t2 = 0.0, h1: UInt64 = 0, h2: UInt64 = 0, seed: UInt64 = 0
        XCTAssertEqual(vt.GetZeroTimeStamp(driver, device, 1, &t1, &h1, &seed), noErr)
        usleep(5_000)
        XCTAssertEqual(vt.GetZeroTimeStamp(driver, device, 1, &t2, &h2, &seed), noErr)
        XCTAssertGreaterThanOrEqual(t2, t1)
        XCTAssertEqual(t1.truncatingRemainder(dividingBy: 16_384), 0)
        XCTAssertGreaterThanOrEqual(h2, h1)

        XCTAssertEqual(vt.StopIO(driver, device, 1), noErr)
        XCTAssertEqual(prop(device, kAudioDevicePropertyDeviceIsRunning, UInt32(9)), 0)
        XCTAssertNotEqual(vt.StopIO(driver, device, 1), noErr, "Unbalanced stop is refused")
    }
}
