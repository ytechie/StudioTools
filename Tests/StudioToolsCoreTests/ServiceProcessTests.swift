import Foundation
import XCTest
@testable import StudioToolsCore

/// End-to-end crash resilience with real, separate processes: the built StudioTools
/// executable runs as renderer, guardian, menu-app stand-in and command client, all
/// against a synthetic world in a private temp folder. No real audio device, output,
/// preference or the user's service state is touched; nothing is audible.
@MainActor
final class ServiceProcessTests: XCTestCase {
    private var dir: URL!
    private var paths: ServicePaths!
    private var world: URL { dir.appendingPathComponent("world.json") }
    private var prefsFile: URL { dir.appendingPathComponent("prefs.json") }
    private var processes: [Process] = []
    private let limits = "startupGrace=2,cleanExitWait=3,retry=2"

    private var executable: URL {
        Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("StudioTools")
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: executable.path), "Run `swift build` first")
        dir = URL(fileURLWithPath: "/tmp/stt-\(UUID().uuidString.prefix(8))")
        paths = ServicePaths(directory: dir.appendingPathComponent("svc"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The user turned the pair on: StudioTools Stereo was at 0.5 with speakers at 0.8, so
        // the screens take over the volume at the same loudness (0.8 × 0.5² = 0.2).
        try SyntheticWorld.desk(selected: SampleSetup.rightSpeakers.uid).write(world)
        let model = DisplaysModel(brightness: SampleSetup.brightness(), audio: FileBackedAudioSystem(world),
                                  store: FilePreferencesStore(prefsFile), engine: FakeFanOutEngine())
        model.enableStereoPair()
        XCTAssertEqual(audio.defaultOutputUID(), NativeOutput.uid)
        XCTAssertEqual(audio.volume(uid: SampleSetup.leftSpeakers.uid) ?? -1, 0.2, accuracy: 1e-9)
        XCTAssertEqual(audio.volume(uid: NativeOutput.uid) ?? -1, 0.2, accuracy: 1e-9)
        XCTAssertTrue(FilePreferencesStore(prefsFile).load().stereoPlaybackOptIn)
        try clearLog()
    }

    override func tearDown() {
        for p in processes where p.isRunning {
            kill(p.processIdentifier, SIGCONT)
            kill(p.processIdentifier, SIGKILL)
            p.waitUntilExit()
        }
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private var audio: FileBackedAudioSystem { FileBackedAudioSystem(world) }

    /// Only while no service process is running (replaces the file).
    private func clearLog() throws {
        var w = try XCTUnwrap(SyntheticWorld.read(world))
        w.log = []
        try w.write(world)
    }

    private func guardianLogContains(_ text: String) -> Bool {
        wait(3, "guardian log: \(text)") { ((try? String(contentsOf: paths.guardianLog, encoding: .utf8)) ?? "").contains(text) } != nil
    }

    // MARK: Harness

    @discardableResult
    private func launch(_ role: String, _ extra: [String] = []) throws -> Process {
        let p = Process()
        p.executableURL = executable
        p.arguments = ["--service", role, "--state-dir", paths.directory.path, "--synthetic-world", world.path,
                       "--prefs", prefsFile.path] + extra
        let log = dir.appendingPathComponent("\(role)-\(processes.count).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let h = try FileHandle(forWritingTo: log)
        p.standardOutput = h
        p.standardError = h
        try p.run()
        processes.append(p)
        return p
    }

    private func renderer(stall: Bool = false) throws -> Process {
        try launch("renderer", stall ? ["--stall-file", dir.appendingPathComponent("stall").path] : [])
    }

    private func guardian() throws -> Process { try launch("guardian", ["--limits", limits]) }

    private func client(_ command: ServiceCommand) throws -> (Int32, String) {
        let p = try launch("client", ["--command", command.rawValue])
        p.waitUntilExit()
        let out = try String(contentsOf: dir.appendingPathComponent("client-\(processes.count - 1).log"), encoding: .utf8)
        return (p.terminationStatus, out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @discardableResult
    private func wait(_ timeout: TimeInterval, _ what: String, _ condition: () -> Bool) -> TimeInterval? {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if condition() { return Date().timeIntervalSince(start) }
            usleep(10_000)
        }
        XCTFail("Timed out after \(timeout) s waiting for \(what)")
        return nil
    }

    private var status: ServiceStatus? { ServiceStatus.read(paths.status) }
    private var heartbeat: HeartbeatPage.Snapshot? { (try? HeartbeatPage(paths.heartbeat, writable: false))?.snapshot() }
    private var log: [String] { SyntheticWorld.read(world)?.log ?? [] }

    private func waitPlaying() {
        wait(8, "renderer playing") { status?.state == .playing && status?.receivingSound == true && (heartbeat?.ioFrames ?? 0) > 4_800 }
    }

    private func waitExit(_ p: Process, _ timeout: TimeInterval = 5) {
        wait(timeout, "process \(p.processIdentifier) exit") { !p.isRunning }
    }

    // MARK: Scenarios

    /// The menu app is just a client: killing it mid-playback doesn't interrupt the
    /// audio callbacks at all.
    func testPlaybackContinuesAcrossAbruptMenuAppExit() throws {
        let r = try renderer()
        try guardian()
        let ui = try launch("ui")
        waitPlaying()
        XCTAssertEqual(status?.route?.source, .native)
        XCTAssertEqual(status?.route?.leftTargets, [0, 1])
        XCTAssertEqual(status?.route?.rightTargets, [8, 9])

        let before = try XCTUnwrap(heartbeat)
        let t0 = HeartbeatPage.now
        kill(ui.processIdentifier, SIGKILL)
        waitExit(ui)
        usleep(2_000_000)
        let after = try XCTUnwrap(heartbeat)
        let t1 = HeartbeatPage.now

        let expected = Double(t1 - t0) / 1e9 * SyntheticFanOutEngine.sampleRate
        let rendered = Double(after.ioFrames - before.ioFrames)
        XCTAssertEqual(rendered / expected, 1, accuracy: 0.05, "Frames kept flowing at the device rate")
        XCTAssertLessThan(after.maxGap, 50_000_000, "No callback gap over 50 ms (max \(Double(after.maxGap) / 1e6) ms)")
        XCTAssertEqual(after.pid, r.processIdentifier)
        XCTAssertTrue(r.isRunning)
        XCTAssertEqual(audio.defaultOutputUID(), NativeOutput.uid)
        XCTAssertEqual(status?.diagnostics?["violations"], 0, "Left and right stayed isolated")
        XCTAssertTrue(log.isEmpty, "Nothing changed outputs or levels: \(log)")
        print("UI kill: \(Int(rendered)) frames in \(String(format: "%.3f", Double(t1 - t0) / 1e9)) s, max gap \(String(format: "%.2f", Double(after.maxGap) / 1e6)) ms")
    }

    /// Renderer killed outright: the guardian switches to the left speakers at a level
    /// no louder than what was playing, volume first, then the output.
    func testRendererCrashFallsBackToSpeakersAtMatchedLevel() throws {
        let r = try renderer()
        try guardian()
        waitPlaying()
        kill(r.processIdentifier, SIGKILL)
        let elapsed = wait(5, "fallback") { audio.defaultOutputUID() == SampleSetup.leftSpeakers.uid }
        print("Renderer SIGKILL → fallback in \(String(format: "%.3f", elapsed ?? -1)) s")
        XCTAssertLessThan(elapsed ?? 99, 1.5)

        let ops = log.map { $0.split(separator: " ", maxSplits: 2)[2] }
        XCTAssertEqual(ops, ["default \(SampleSetup.leftSpeakers.uid)"],
                       "The screens already play at the volume (0.2): only the output changes")
        XCTAssertEqual(audio.volume(uid: SampleSetup.leftSpeakers.uid) ?? -1, 0.2, accuracy: 1e-9)
        XCTAssertTrue(guardianLogContains("stopped unexpectedly"))

        // launchd starts a new renderer; it stays idle on the speakers. When the user
        // picks StudioTools Stereo again it plays and puts the speaker level back.
        let r2 = try renderer()
        wait(5, "new renderer idle") { status?.state == .idle && status?.pid == r2.processIdentifier }
        try audio.mutate("user selects StudioTools Stereo") { $0.defaultUID = NativeOutput.uid }
        waitPlaying()
        XCTAssertEqual(audio.volume(uid: SampleSetup.leftSpeakers.uid) ?? -1, 0.2, accuracy: 1e-9, "Still the one volume")
        XCTAssertNil(FallbackRecord.read(paths.fallbackRecord))
    }

    /// A renderer that stops responding (stopped process) is detected, fallen back
    /// from, and then terminated so launchd can start a fresh one.
    func testHungRendererFallsBackAndIsStopped() throws {
        let r = try renderer()
        try guardian()
        waitPlaying()
        kill(r.processIdentifier, SIGSTOP)
        let elapsed = wait(6, "fallback") { audio.defaultOutputUID() == SampleSetup.leftSpeakers.uid }
        print("Renderer hung (SIGSTOP) → fallback in \(String(format: "%.3f", elapsed ?? -1)) s")
        XCTAssertLessThan(elapsed ?? 99, 3)
        waitExit(r)
        XCTAssertEqual(r.terminationReason, .uncaughtSignal)
        XCTAssertEqual(r.terminationStatus, SIGKILL)
        XCTAssertTrue(guardianLogContains("Stopping unresponsive renderer \(r.processIdentifier)"))
    }

    /// The audio device stops calling back while the renderer itself is fine.
    func testStalledAudioFallsBackWithoutKillingRenderer() throws {
        let r = try renderer(stall: true)
        try guardian()
        waitPlaying()
        FileManager.default.createFile(atPath: dir.appendingPathComponent("stall").path, contents: nil)
        let elapsed = wait(5, "fallback") { audio.defaultOutputUID() == SampleSetup.leftSpeakers.uid }
        print("Audio stall → fallback in \(String(format: "%.3f", elapsed ?? -1)) s")
        XCTAssertTrue(r.isRunning)
        XCTAssertTrue(guardianLogContains("Audio stopped reaching"))
    }

    /// Silence is not a failure: callbacks keep running with nothing to play.
    func testSilenceNeverTriggersFallback() throws {
        try audio.mutate("silent source") { $0.inputSilent = true }
        try clearLog()
        try renderer()
        try guardian()
        wait(8, "renderer playing") { status?.state == .playing && (heartbeat?.ioFrames ?? 0) > 4_800 }
        usleep(5_000_000)
        XCTAssertEqual(status?.receivingSound, false)
        XCTAssertEqual(audio.defaultOutputUID(), NativeOutput.uid)
        XCTAssertTrue(log.isEmpty, "\(log)")
    }

    /// Headphones (or any other output the user picks) are never diverted, even when
    /// the renderer dies right after.
    func testRendererCrashNeverDivertsHeadphones() throws {
        let r = try renderer()
        let g = try guardian()
        waitPlaying()
        try audio.mutate("user selects headphones") { $0.defaultUID = SampleSetup.headphones.uid }
        wait(3, "renderer stops") { status?.state == .idle }
        kill(r.processIdentifier, SIGKILL)
        usleep(4_000_000)
        XCTAssertEqual(audio.defaultOutputUID(), SampleSetup.headphones.uid)
        let others = log.filter { !$0.contains(" \(getpid()) ") }
        XCTAssertTrue(others.isEmpty, "Only the user's own change: \(log)")
        XCTAssertTrue(g.isRunning)
    }

    /// Three crashes within two minutes pause playback; the guardian then moves sound
    /// to the speakers, and only an explicit Start clears the pause.
    func testCrashLoopPausesPlaybackUntilExplicitStart() throws {
        for i in 0..<3 {
            let r = try renderer()
            wait(8, "renderer \(i) playing") { status?.pid == r.processIdentifier && status?.state == .playing }
            kill(r.processIdentifier, SIGKILL)
            waitExit(r)
        }
        try clearLog()
        let r = try renderer()
        wait(5, "paused") { status?.state == .pausedAfterCrashes && status?.pid == r.processIdentifier }
        XCTAssertEqual(heartbeat?.ioFrames, 0, "Nothing plays while paused")
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.tripped.path))

        try guardian()
        let elapsed = wait(5, "fallback") { audio.defaultOutputUID() == SampleSetup.leftSpeakers.uid }
        print("Crash loop → fallback \(String(format: "%.3f", elapsed ?? -1)) s after the guardian started")
        XCTAssertTrue(guardianLogContains("Switched to"))

        try audio.mutate("user selects StudioTools Stereo") { $0.defaultUID = NativeOutput.uid }
        let (code, reply) = try client(.start)
        XCTAssertEqual(code, 0, reply)
        XCTAssertEqual(reply, "ok playing")
        waitPlaying()
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.tripped.path))
    }

    /// launchd's SIGTERM (logout, shutdown, turning background playback off) is a
    /// clean exit: no output change, and the guardian waits before treating a
    /// selected-but-unplayed output as abandoned.
    func testCleanStopIsNotACrash() throws {
        let r = try renderer()
        try guardian()
        waitPlaying()
        let t0 = Date()
        kill(r.processIdentifier, SIGTERM)
        waitExit(r)
        XCTAssertEqual(r.terminationStatus, 0)
        XCTAssertTrue(heartbeat?.flags.contains(.cleanExit) == true)
        XCTAssertEqual(status?.state, .stopping)
        XCTAssertEqual(audio.defaultOutputUID(), NativeOutput.uid, "Renderer itself never switches on exit")
        wait(8, "abandoned fallback") { audio.defaultOutputUID() == SampleSetup.leftSpeakers.uid }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(t0), 3, "Not before the clean-exit wait")

        // And a clean exit doesn't count toward the crash limit.
        try audio.mutate("user selects StudioTools Stereo") { $0.defaultUID = NativeOutput.uid }
        try renderer()
        waitPlaying()
        XCTAssertEqual((try? Data(contentsOf: paths.crashLedger))?.count ?? 0, 0, "No crash recorded")
    }

    /// Only one renderer per user: a second copy exits without touching playback.
    func testSecondRendererExitsAndCommandsNeedSameExecutable() throws {
        let r = try renderer()
        waitPlaying()
        let second = try renderer()
        waitExit(second, 5)
        XCTAssertEqual(second.terminationStatus, 75)
        XCTAssertTrue(r.isRunning)
        XCTAssertEqual(status?.pid, r.processIdentifier)

        let (code, reply) = try client(.ping)
        XCTAssertEqual(code, 0)
        XCTAssertEqual(reply, "ok \(r.processIdentifier)")
        // This test process is a different executable: refused before reading.
        XCTAssertThrowsError(try ServiceClient.send(.ping, socket: paths.socket, timeout: 1))
    }
}
