import AVFoundation
import CoreAudio
import StudioToolsCore
import Synchronization

/// Only the selected device's I/O callback writes samples. Read them after
/// stopping the device.
@available(macOS 15, *)
private final class SweepBuffer: @unchecked Sendable {
    let ready = Atomic(false)
    let armed = Atomic(false)
    private let storage: UnsafeMutablePointer<Float>
    private let capacity: Int
    private var count = 0
    private var nextTime: Double?
    private var gap = false

    init(rate: Double, duration: Double) {
        capacity = Int(rate * (duration + 0.4))
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit { storage.deallocate() }

    func append(_ input: UnsafePointer<AudioBufferList>, time: AudioTimeStamp) {
        guard count < capacity, input.pointee.mNumberBuffers > 0 else { return }
        let buffer = input.pointee.mBuffers
        let channels = Int(buffer.mNumberChannels)
        guard channels > 0, let data = buffer.mData else { return }
        let frames = Int(buffer.mDataByteSize) / (channels * MemoryLayout<Float>.size)
        guard frames > 0 else { return }
        guard armed.load(ordering: .acquiring) else {
            ready.store(true, ordering: .releasing)
            return
        }
        if time.mFlags.contains(.sampleTimeValid) {
            if let nextTime, abs(nextTime - time.mSampleTime) > 1 { gap = true }
            nextTime = time.mSampleTime + Double(frames)
        }
        let samples = data.assumingMemoryBound(to: Float.self)
        for i in 0..<min(frames, capacity - count) {
            storage[count] = samples[i * channels]
            count += 1
        }
    }

    func read() throws -> [Float] {
        guard !gap else { throw AudioSystemError.verification("Microphone audio skipped. Try measuring again.") }
        return Array(UnsafeBufferPointer(start: storage, count: count))
    }
}

@MainActor
final class MicrophoneMeasurement: ObservableObject {
    enum Mode {
        case timing, response
        var duration: Double { self == .response ? FrequencyResponse.duration : TimingMeasurement.duration }
    }
    @Published private(set) var mode: Mode = .timing
    @Published private(set) var response: FrequencyResponse.Result?
    @Published private(set) var responseCurve: TargetCurve = .original
    @Published private(set) var inputs: [(uid: String, name: String)] = []
    @Published private(set) var running = false
    @Published private(set) var message: String?
    @Published private(set) var denied = false
    @Published var selected = "" {
        didSet {
            if selected != oldValue {
                message = nil
                response = nil
                if !preview { UserDefaults.standard.set(selected, forKey: "timing.microphone") }
            }
        }
    }
    private var task: Task<Void, Never>?
    private var volumeSession: SweepVolume?
    private let audio = CoreAudioSystem()
    private let preview: Bool

    init(preview: Bool = false, example: FrequencyResponse.Result? = nil) {
        self.preview = preview
        if preview {
            inputs = [("demo", "Shure MV7+")]
            selected = "demo"
            response = example
        } else {
            selected = UserDefaults.standard.string(forKey: "timing.microphone") ?? ""
        }
    }

    func refresh() {
        guard !preview else { return }
        inputs = audio.microphones()
        if running && !inputs.contains(where: { $0.uid == selected }) { cancel() }
    }

    func cancel(shuttingDown: Bool = false) {
        task?.cancel()
        // Quit and sleep may not give the task another run-loop turn.
        if shuttingDown, let session = volumeSession {
            do { try session.restore() }
            catch { message = "\(error)" }
        }
    }

    private func measureLevels(_ levels: [Double], uid: String, engine: TapFanOutEngine,
                               mixer: FanOutMixer) async throws -> [FrequencyResponse.Result] {
        let session = try SweepVolume(audio: audio, speakers: mixer.route.speakers, levels: levels)
        volumeSession = session
        mixer.holdMusic(true)
        defer { volumeSession = nil; mixer.holdMusic(false) }
        var results: [FrequencyResponse.Result] = []
        do {
            try await Task.sleep(for: .milliseconds(100))
            for (index, level) in levels.enumerated() {
                try Task.checkCancellation()
                guard engine.measurementMixer === mixer, audio.deviceID(uid: uid) != nil else {
                    throw AudioSystemError.verification("Audio devices changed. Repeat this position.")
                }
                message = "Level \(index + 1) of \(levels.count) · \(Int((level * 100).rounded()))% volume. Keep the mic still."
                try session.select(index)
                try await Task.sleep(for: .milliseconds(400))
                let (samples, rate) = try await capture(uid: uid, engine: engine, mixer: mixer,
                                                        mode: .response, expectedVolume: level)
                results.append(try await analyzeResponse(samples, rate: rate))
            }
        } catch {
            // Drain the last sweep and up to 50 ms of speaker delay before
            // returning the hardware to a potentially higher volume.
            mixer.stopMeasurement()
            await Task.detached { try? await Task.sleep(for: .milliseconds(100)) }.value
            try session.restore()
            throw error
        }
        try session.restore()
        try Task.checkCancellation()
        guard engine.measurementMixer === mixer else {
            throw AudioSystemError.verification("Stereo restarted. Repeat this position.")
        }
        return results
    }

    private func analyzeResponse(_ samples: [Float], rate: Double) async throws -> FrequencyResponse.Result {
        let analysis = Task.detached(priority: .userInitiated) {
            try FrequencyResponse.analyze(samples, rate: rate)
        }
        return try await withTaskCancellationHandler {
            try await analysis.value
        } onCancel: { analysis.cancel() }
    }

    func start(engine: TapFanOutEngine, timing: SpeakerTiming, mode: Mode, curve: TargetCurve = .original, expectedVolume: Double? = nil,
               levels: [Double]? = nil, onResponse: (([FrequencyResponse.Result]) throws -> Void)? = nil) {
        guard !running else { return }
        self.mode = mode
        let uid = selected
        running = true
        denied = false
        message = "Checking microphone access…"
        task = Task {
            defer { running = false; task = nil }
            do {
                guard await AVCaptureDevice.requestAccess(for: .audio) else {
                    denied = true
                    throw AudioSystemError.verification("Allow microphone access for StudioTools in Privacy & Security.")
                }
                try Task.checkCancellation()
                guard let mixer = engine.measurementMixer, mixer.targetGain > 0,
                      mixer.route.source == .xdr, !mixer.testPlaying,
                      audio.defaultOutputUID() == mixer.route.speakers.last else {
                    throw AudioSystemError.verification("Select the XDR, unmute it and stop any speaker tests.")
                }
                let delay = timing.delays(for: mixer.route.speakers)
                if let levels {
                    let results = try await measureLevels(levels, uid: uid, engine: engine, mixer: mixer)
                    response = results[results.count / 2]
                    responseCurve = curve
                    message = nil
                    try onResponse?(results)
                    return
                }
                message = mode == .response ? "Measuring four sweeps. Keep the mic still." : "Measuring for five seconds. Keep the mic still."
                let (samples, rate) = try await capture(uid: uid, engine: engine, mixer: mixer, mode: mode, expectedVolume: expectedVolume)
                if mode == .response {
                    message = "Comparing frequency bands…"
                    let result = try await analyzeResponse(samples, rate: rate)
                    try Task.checkCancellation()
                    guard engine.measurementMixer === mixer else {
                        throw AudioSystemError.verification("The stereo route changed. Repeat the measurement.")
                    }
                    response = result
                    responseCurve = curve
                    message = nil
                    try onResponse?([result])
                    return
                }
                message = "Comparing sweep arrivals…"
                let analysis = Task.detached(priority: .userInitiated) {
                    try TimingMeasurement.analyze(samples, rate: rate)
                }
                let result = try await withTaskCancellationHandler {
                    try await analysis.value
                } onCancel: { analysis.cancel() }
                try Task.checkCancellation()
                let offset = result.rightMinusLeftMS
                let total = result.suggestedDelay(currentLeft: delay.left, currentRight: delay.right)
                let first = offset > 0 ? "Studio Display" : "XDR"
                let arrival = abs(offset) < 0.05 ? "Aligned within 0.1 ms." :
                    String(format: "%@ arrives %.1f ms early.", first, abs(offset))
                let suggestion: String
                if abs(total) > SpeakerTiming.maxMilliseconds {
                    suggestion = "Outside the 50 ms adjustment range."
                } else if abs(total) < 0.05 {
                    suggestion = "Suggested setting: no delay."
                } else {
                    suggestion = String(format: "Suggested setting: delay %@ by %.1f ms.",
                                        total > 0 ? "Studio Display (left)" : "XDR (right)", SpeakerTiming.clamp(abs(total)))
                }
                message = "\(arrival) \(suggestion)\n\(result.pairs) of 5 readings agree. " +
                    String(format: "Spread: %.2f ms. Settings unchanged.", result.spreadMS)
            } catch is CancellationError {
                message = "Measurement canceled."
            } catch {
                message = "\(error)"
            }
        }
    }

    private func capture(uid: String, engine: TapFanOutEngine, mixer: FanOutMixer, mode: Mode,
                         expectedVolume: Double?) async throws -> ([Float], Double) {
        guard #available(macOS 15, *), let id = audio.deviceID(uid: uid), HAL.channels(id, kAudioObjectPropertyScopeInput) > 0,
              HAL.allFloat32(id, kAudioDevicePropertyScopeInput) else {
            throw AudioSystemError.verification("Selected microphone unavailable or unsupported. Choose another input.")
        }
        let rate = audio.nominalSampleRate(id)
        guard (16_000...192_000).contains(rate) else {
            throw AudioSystemError.verification("Choose a mic running at 16–192 kHz.")
        }
        if mode == .response, min(rate, mixer.sampleRate) < 44_100 {
            throw AudioSystemError.verification("Frequency sweeps need a microphone and speakers running at 44.1 kHz or higher.")
        }
        let speakers = mixer.route.speakers
        let levels = speakers.map { audio.volume(uid: $0) }
        if let expectedVolume, let master = levels.last ?? nil, abs(master - expectedVolume) >= 0.005 {
            throw AudioSystemError.verification("Restore the volume used at the center position and retry.")
        }
        func levelsStable() -> Bool {
            zip(speakers, levels).allSatisfy { uid, initial in
                guard let initial, let current = audio.volume(uid: uid) else { return false }
                return initial > 0 && abs(initial - current) < 0.005 && audio.isMuted(uid: uid) == false
            }
        }
        if mode == .response && !levelsStable() {
            throw AudioSystemError.verification("Check that both displays are unmuted and have audible volume.")
        }
        let buffer = SweepBuffer(rate: rate, duration: mode.duration)
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, id, nil) { _, input, stamp, output, _ in
            for b in UnsafeMutableAudioBufferListPointer(output) {
                if let data = b.mData { memset(data, 0, Int(b.mDataByteSize)) }
            }
            buffer.append(input, time: stamp.pointee)
        }
        guard status == noErr, let proc else { throw AudioSystemError.status("Preparing microphone", status) }
        var started = false
        defer {
            mixer.stopMeasurement()
            if started { AudioDeviceStop(id, proc) }
            AudioDeviceDestroyIOProcID(id, proc)
        }
        let start = AudioDeviceStart(id, proc)
        guard start == noErr else { throw AudioSystemError.status("Starting microphone", start) }
        started = true
        for _ in 0..<100 {
            if buffer.ready.load(ordering: .acquiring) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        // Keep microphone startup transients out of the room-noise baseline.
        if mode == .response { try await Task.sleep(for: .milliseconds(250)) }
        guard buffer.ready.load(ordering: .acquiring), engine.measurementMixer === mixer else {
            throw AudioSystemError.verification("No microphone input or stereo unavailable. Check the devices and retry.")
        }
        try Task.checkCancellation()
        buffer.armed.store(true, ordering: .releasing)
        mixer.startMeasurement(response: mode == .response)
        for _ in 0..<(Int(ceil(mode.duration * 10)) + 2) {
            try await Task.sleep(for: .milliseconds(100))
            guard engine.measurementMixer === mixer, mixer.targetGain > 0,
                  audio.defaultOutputUID() == mixer.route.speakers.last, audio.deviceID(uid: uid) == id else {
                throw AudioSystemError.verification("Audio route changed. Check the speakers and microphone, then retry.")
            }
            if mode == .response && !levelsStable() {
                throw AudioSystemError.verification("Speaker volume changed. Keep the volume steady and try again.")
            }
        }
        let stop = AudioDeviceStop(id, proc)
        guard stop == noErr else { throw AudioSystemError.status("Stopping microphone", stop) }
        started = false
        guard audio.nominalSampleRate(id) == rate else {
            throw AudioSystemError.verification("Microphone sample rate changed. Try again.")
        }
        return (try buffer.read(), rate)
    }
}
