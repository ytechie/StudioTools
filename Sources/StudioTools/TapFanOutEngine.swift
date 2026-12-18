import AudioToolbox
import CoreAudio
import Foundation
import StudioToolsCore

/// Driverless fan-out. macOS plays apps' stereo into the StudioTools aggregate (left
/// on channel 1, right on channel 10). Two private process taps read that aggregate's
/// streams and mute its raw output while they are read, so nothing plays twice. A
/// private engine aggregate (both speakers plus the taps) runs `FanOutMixer`, which
/// copies Left to both front channels of the left screen and Right to both front
/// channels of the right screen. StudioTools' own process is excluded from the taps,
/// so its output can't feed back into them.
///
/// Reading the taps needs the user's System Audio Recording permission. Nothing is
/// recorded, stored or sent anywhere. Test tones without a running engine use an
/// output-only engine with no taps, so they never need that permission.
final class TapFanOutEngine: FanOutEngine {
    static let engineUID = "local.StudioTools.Displays.FanOut"
    static let testUID = "local.StudioTools.Displays.FanOutTest"

    @available(macOS 26, *)
    static func xdrTap(uid: String, own: AudioObjectID, extra: [String]) throws -> CATapDescription {
        let tap = CATapDescription(__excludingProcesses: [NSNumber(value: own)], andDeviceUID: uid, withStream: 0)
        let exclusions = Set(["local.StudioTools"] + extra)
        tap.bundleIDs = exclusions.sorted()
        tap.isProcessRestoreEnabled = true
        guard tap.isExclusive, tap.__processes.contains(NSNumber(value: own)),
              Set(tap.bundleIDs).isSuperset(of: exclusions) else {
            throw AudioSystemError.verification("Core Audio did not accept the audio exclusions.")
        }
        return tap
    }

    private let audio: CoreAudioSystem
    private var running: Session?
    private var test: Session?
    private var testGeneration = 0
    /// Silent until the model sets a gain, so nothing starts at unity by default.
    private var gain: Float = 0
    private var delay: (left: Double, right: Double) = (0, 0)

    /// Held while playing so the menu app and the background renderer never both play.
    private let engineLock: FileLock?
    private var pulse: UnsafeMutablePointer<UInt64>?

    init(audio: CoreAudioSystem, paths: ServicePaths? = .standard) {
        self.audio = audio
        if let paths, (try? paths.prepare()) != nil {
            engineLock = FileLock(paths.engineLock)
        } else {
            engineLock = nil
        }
    }

    func attachPulse(_ page: UnsafeMutablePointer<UInt64>?) {
        pulse = page
        running?.mixer.attachPulse(page)
    }

    var runningRoute: FanOutRoute? { running?.mixer.route }
    var measurementMixer: FanOutMixer? { running?.mixer }
    var renderedFrames: UInt64 { running?.mixer.renderedFrames ?? 0 }
    var receivingSound: Bool { running?.mixer.receivedSound() ?? false }

    func start(plan: AggregatePlan, source: FanOutSource) throws {
        stop()
        stopTest()
        guard #available(macOS 14.2, *) else {
            throw AudioSystemError.verification("Stereo playback needs macOS 14.2 or later.")
        }
        if source.kind == .xdr && engineLock == nil {
            throw AudioSystemError.verification("Cannot reserve the stereo engine.")
        }
        if let engineLock, !engineLock.tryLock() { throw FanOutEngineBusy() }
        do {
            running = try Session.make(audio: audio, plan: plan, uid: Self.engineUID, source: source, gain: gain, delay: delay, pulse: pulse)
        } catch {
            engineLock?.unlock()
            throw error
        }
    }

    func stop() {
        running?.close()
        running = nil
        engineLock?.unlock()
    }

    func setGain(_ gain: Float) {
        self.gain = gain
        running?.mixer.setGain(gain)
    }

    func setDelay(left: Double, right: Double) {
        delay = (left, right)
        running?.mixer.setDelay(leftMilliseconds: left, rightMilliseconds: right)
        test?.mixer.setDelay(leftMilliseconds: left, rightMilliseconds: right)
    }

    var clicksPlaying: Bool { running?.mixer.clicksPlaying == true || test?.mixer.clicksPlaying == true }

    func stopClicks() {
        running?.mixer.stopClicks()
        if test?.mixer.clicksPlaying == true { stopTest() }
    }

    func play(_ signal: TestSignal, plan: AggregatePlan) throws {
        if let running {
            running.mixer.start(signal)
            return
        }
        stopTest()
        let session = try Session.make(audio: audio, plan: plan, uid: Self.testUID, source: nil, gain: gain, delay: delay)
        session.mixer.start(signal)
        test = session
        testGeneration += 1
        guard case .tone = signal else { return }
        let generation = testGeneration
        let longestDelay = max(delay.left, delay.right) / 1000
        DispatchQueue.main.asyncAfter(deadline: .now() + FanOutMixer.toneSeconds + longestDelay + 0.3) { [weak self] in
            guard let self, self.testGeneration == generation else { return }
            self.stopTest()
        }
    }

    /// Builds the output-only engine device for `plan`, reads back its layout and
    /// removes it, without creating taps or starting audio I/O (silent, no permission).
    func verifyStructure(plan: AggregatePlan) throws -> String {
        let session = try Session.make(audio: audio, plan: plan, uid: Self.testUID, source: nil, gain: 0, delay: (0, 0), startIO: false)
        defer { session.close() }
        return session.describe()
    }

    private func stopTest() {
        test?.close()
        test = nil
    }
}

/// One engine aggregate with its taps and I/O proc. `close()` releases everything
/// in reverse order and is safe on a partly built session.
private final class Session {
    let mixer: FanOutMixer
    private var taps: [AudioObjectID] = []
    private var device: AudioObjectID = 0
    private var proc: AudioDeviceIOProcID?
    private var started = false

    private init(mixer: FanOutMixer) { self.mixer = mixer }

    static func make(audio: CoreAudioSystem, plan: AggregatePlan, uid: String, source: FanOutSource?, gain: Float, delay: (left: Double, right: Double), startIO: Bool = true, pulse: UnsafeMutablePointer<UInt64>? = nil) throws -> Session {
        guard let left = audio.deviceID(uid: plan.subdevices[0].uid), audio.deviceID(uid: plan.subdevices[1].uid) != nil else {
            throw AudioSystemError.deviceMissing(plan.subdevices.map(\.uid).joined(separator: ", "))
        }
        let route = FanOutRoute(plan, source: source?.kind ?? .pairAggregate)
        let session = Session(mixer: FanOutMixer(route: route, sampleRate: audio.nominalSampleRate(left), gain: gain, delay: delay))
        session.mixer.attachPulse(pulse)
        do {
            try session.build(audio: audio, plan: plan, uid: uid, source: source, startIO: startIO)
            return session
        } catch {
            session.close()
            throw error
        }
    }

    private func build(audio: CoreAudioSystem, plan: AggregatePlan, uid: String, source: FanOutSource?, startIO: Bool) throws {
        var tapList: [[String: Any]] = []
        var wantInputs = 0
        if let source {
            guard #available(macOS 14.2, *) else { throw AudioSystemError.verification("Stereo playback needs macOS 14.2 or later.") }
            guard let sourceID = audio.deviceID(uid: source.uid) else { throw AudioSystemError.deviceMissing(source.uid) }
            let own = try HAL.ownProcessObject()
            let streams = HAL.streamCount(sourceID, scope: kAudioObjectPropertyScopeOutput)
            switch source.kind {
            case .pairAggregate:
                guard streams == plan.subdevices.count else {
                    throw AudioSystemError.verification("The stereo pair has \(streams) output streams; expected \(plan.subdevices.count).")
                }
                wantInputs = plan.totalOutputChannels
            case .native:
                let channels = HAL.channels(sourceID, kAudioObjectPropertyScopeOutput)
                guard streams == 1, channels == 2 else {
                    throw AudioSystemError.verification("StudioTools Stereo has \(streams) output streams and \(channels) channels; expected 1 and 2.")
                }
                wantInputs = 2
            case .xdr:
                guard #available(macOS 26, *), streams == 1,
                      HAL.channels(sourceID, kAudioObjectPropertyScopeOutput) == 8 else {
                    throw AudioSystemError.verification("Expected one eight-channel XDR stream on macOS 26 or later.")
                }
                wantInputs = 8
            }
            for stream in 0..<streams {
                let d: CATapDescription
                if #available(macOS 26, *), source.kind == .xdr {
                    d = try TapFanOutEngine.xdrTap(uid: source.uid, own: own, extra: source.excludedApps)
                } else {
                    d = CATapDescription(__excludingProcesses: [NSNumber(value: own)], andDeviceUID: source.uid, withStream: stream)
                }
                d.name = "StudioTools stereo \(stream + 1)"
                d.isPrivate = true
                d.muteBehavior = .mutedWhenTapped
                var tap: AudioObjectID = 0
                let status = AudioHardwareCreateProcessTap(d, &tap)
                guard status == noErr else { throw AudioSystemError.status("Creating the stereo tap", status) }
                taps.append(tap)
                tapList.append([kAudioSubTapUIDKey: d.uuid.uuidString, kAudioSubTapDriftCompensationKey: 1])
            }
        }

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "StudioTools Stereo Engine",
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceSubDeviceListKey: plan.subdevices.map {
                [kAudioSubDeviceUIDKey: $0.uid, kAudioSubDeviceDriftCompensationKey: $0.driftCompensation ? 1 : 0] as [String: Any]
            },
            kAudioAggregateDeviceMainSubDeviceKey: plan.clockUID,
            kAudioAggregateDeviceClockDeviceKey: plan.clockUID,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceTapListKey: tapList,
            kAudioAggregateDeviceTapAutoStartKey: 0,
        ]
        var id: AudioObjectID = 0
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &id)
        guard status == noErr else { throw AudioSystemError.status("Creating the stereo engine", status) }
        device = id

        let lanes = plan.totalOutputChannels
        let deadline = Date().addingTimeInterval(3)
        while (HAL.channels(id, kAudioObjectPropertyScopeOutput) < lanes || HAL.channels(id, kAudioObjectPropertyScopeInput) < wantInputs) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let outs = HAL.channels(id, kAudioObjectPropertyScopeOutput)
        let ins = HAL.channels(id, kAudioObjectPropertyScopeInput)
        guard outs == lanes, ins == wantInputs else {
            throw AudioSystemError.verification("The stereo engine has \(ins) inputs and \(outs) outputs; expected \(wantInputs) and \(lanes).")
        }
        for scope in [kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeInput] where !HAL.allFloat32(id, scope) {
            throw AudioSystemError.verification("The stereo engine uses a sample format StudioTools can't mix.")
        }

        guard startIO else { return }
        if let source, source.kind == .xdr, audio.defaultOutputUID() != source.uid {
            throw AudioSystemError.verification("The default output changed during setup.")
        }
        let mixer = self.mixer
        var procID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, id, nil) { _, input, _, output, _ in
            let first = UnsafeMutableAudioBufferListPointer(output).first
            guard let first, first.mNumberChannels > 0 else { return }
            let frames = Int(first.mDataByteSize) / (Int(first.mNumberChannels) * MemoryLayout<Float>.size)
            mixer.render(input: input, output: output, frames: frames)
        }
        guard procStatus == noErr, let procID else { throw AudioSystemError.status("Preparing the stereo engine", procStatus) }
        proc = procID
        let startStatus = AudioDeviceStart(id, procID)
        guard startStatus == noErr else { throw AudioSystemError.status("Starting the stereo engine", startStatus) }
        started = true
    }

    func describe() -> String {
        let outStreams = HAL.streams(device, scope: kAudioObjectPropertyScopeOutput).map { s -> String in
            var a = HAL.address(kAudioStreamPropertyVirtualFormat)
            var f = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            AudioObjectGetPropertyData(s, &a, 0, nil, &size, &f)
            return "\(f.mChannelsPerFrame)ch \(Int(f.mSampleRate))Hz \(f.mBitsPerChannel)-bit\(f.mFormatFlags & kAudioFormatFlagIsFloat != 0 ? " float" : "")"
        }
        return "outputs=\(HAL.channels(device, kAudioObjectPropertyScopeOutput)) inputs=\(HAL.channels(device, kAudioObjectPropertyScopeInput)) streams=\(outStreams) route=\(mixer.route.summary)"
    }

    func close() {
        if started, let proc { AudioDeviceStop(device, proc) }
        started = false
        if let proc { AudioDeviceDestroyIOProcID(device, proc) }
        proc = nil
        if device != 0 { AudioHardwareDestroyAggregateDevice(device) }
        device = 0
        if #available(macOS 14.2, *) {
            for tap in taps { AudioHardwareDestroyProcessTap(tap) }
        }
        taps = []
    }

    deinit { close() }
}

/// Small read-only HAL helpers for the engine.
enum HAL {
    static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func ownProcessObject() throws -> AudioObjectID {
        var a = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var object: AudioObjectID = 0
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        guard status == noErr, object != 0 else { throw AudioSystemError.status("Finding StudioTools' audio process", status) }
        return object
    }

    static func channels(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func streams(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> [AudioObjectID] {
        var a = address(kAudioDevicePropertyStreams, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func streamCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int { streams(id, scope: scope).count }

    /// Every stream in `scope` presents 32-bit float samples to I/O procs.
    static func allFloat32(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Bool {
        streams(id, scope: scope).allSatisfy { s in
            var a = address(kAudioStreamPropertyVirtualFormat)
            var f = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            guard AudioObjectGetPropertyData(s, &a, 0, nil, &size, &f) == noErr else { return false }
            return f.mFormatID == kAudioFormatLinearPCM && f.mFormatFlags & kAudioFormatFlagIsFloat != 0 && f.mBitsPerChannel == 32
        }
    }
}
