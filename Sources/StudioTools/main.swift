import AppKit
import Foundation

let arguments = CommandLine.arguments
if arguments.contains("--xdr-trial") || arguments.contains("--check-xdr") {
    MainActor.assumeIsolated { runXDRExperiment(checkOnly: arguments.contains("--check-xdr")) }
} else if arguments.contains("--service") {
    MainActor.assumeIsolated { runService(arguments) }
} else if arguments.contains("--diagnose") {
    MainActor.assumeIsolated { runDiagnostics() }
} else if arguments.contains("--verify-engine-device") {
    MainActor.assumeIsolated { verifyEngineDevice() }
} else if let i = arguments.firstIndex(of: "--render-snapshots"), i + 1 < arguments.count {
    MainActor.assumeIsolated {
        do { try renderSnapshots(to: URL(fileURLWithPath: arguments[i + 1])) } catch { print("error: \(error)"); exit(1) }
    }
} else {
    StudioToolsApp.main()
}
