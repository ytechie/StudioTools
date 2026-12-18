// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioTools",
    platforms: [.macOS(.v14)],
    targets: [
        // Lock-free words shared with the audio I/O thread.
        .target(name: "StudioToolsRT"),
        .target(name: "StudioToolsCore", dependencies: ["StudioToolsRT"]),
        .executableTarget(
            name: "StudioTools",
            dependencies: ["StudioToolsCore"],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("ApplicationServices"),
            ]
        ),
        // The StudioTools Stereo AudioServerPlugIn. scripts/build-driver.sh compiles this
        // same source into StudioToolsAudio.driver; here it's built so tests can host it.
        .target(
            name: "StudioToolsAudioDriver",
            linkerSettings: [.linkedFramework("CoreAudio"), .linkedFramework("CoreFoundation")]
        ),
        .testTarget(name: "StudioToolsCoreTests", dependencies: ["StudioToolsCore"]),
        .testTarget(name: "StudioToolsDriverTests", dependencies: ["StudioToolsAudioDriver", "StudioToolsCore"]),
    ],
    swiftLanguageModes: [.v5]
)
