// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Takeshot",
    platforms: [.macOS("13.3")], // whisper.framework needs 13.3
    dependencies: [
        // Automatic updates (https://sparkle-project.org). The framework is
        // copied into the app bundle by the Makefile.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        // Captions (https://github.com/ggml-org/whisper.cpp, MIT): the project's own prebuilt
        // framework, Metal included. Copied into the app bundle by the Makefile and release.sh.
        .binaryTarget(
            name: "whisper",
            url: "https://github.com/ggml-org/whisper.cpp/releases/download/b5907/whisper-b5907-xcframework.zip",
            checksum: "2482ad38f3c8f25a0521d284c9ad3e5838aaa812f57c936f32624b9b7b1bc36c"
        ),
        .executableTarget(
            name: "Takeshot",
            dependencies: [.product(name: "Sparkle", package: "Sparkle"), "whisper"],
            path: "Sources/Takeshot",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreImage"),
                .linkedFramework("ApplicationServices"),
                // Find Sparkle.framework inside the app bundle at runtime.
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
                // On-device AI (macOS 26+); weak so the app still opens on macOS 13–15.
                .unsafeFlags(["-Xlinker", "-weak_framework", "-Xlinker", "FoundationModels"]),
            ]
        )
    ]
)
