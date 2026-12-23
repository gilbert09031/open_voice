// swift-tools-version: 6.2
import PackageDescription

let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "VoiceInput",
    platforms: [.macOS(.v26)],
    targets: [
        .target(name: "VoiceCore", swiftSettings: v5),
        .target(name: "VoiceSpeech", dependencies: ["VoiceCore"], swiftSettings: v5),
        .executableTarget(name: "VoiceSpeechChecks", dependencies: ["VoiceCore", "VoiceSpeech"], swiftSettings: v5),
        .target(name: "VoicePolish", dependencies: ["VoiceCore"], swiftSettings: v5),
        .executableTarget(name: "VoicePolishChecks", dependencies: ["VoiceCore", "VoicePolish"], swiftSettings: v5),
        .target(name: "VoiceAgent", dependencies: ["VoiceCore", "VoicePolish"], swiftSettings: v5),
        .executableTarget(name: "VoiceAgentChecks", dependencies: ["VoiceCore", "VoiceAgent"], swiftSettings: v5),
        .target(name: "VoiceMedia", dependencies: ["VoiceCore"], swiftSettings: v5),
        .executableTarget(name: "VoiceMediaChecks", dependencies: ["VoiceCore", "VoiceMedia"], swiftSettings: v5),
        .target(name: "VoiceInsert", dependencies: ["VoiceCore"], swiftSettings: v5),
        .executableTarget(name: "VoiceInsertChecks", dependencies: ["VoiceCore", "VoiceInsert"], swiftSettings: v5),
        .target(name: "VoiceUI", dependencies: ["VoiceCore"], swiftSettings: v5),
        .executableTarget(name: "VoiceUIChecks", dependencies: ["VoiceCore", "VoiceUI"], swiftSettings: v5),
        .target(name: "VoiceStorage", dependencies: ["VoiceCore"], swiftSettings: v5),
        .executableTarget(name: "VoiceStorageChecks", dependencies: ["VoiceCore", "VoiceStorage"], swiftSettings: v5),
        .target(name: "VoiceFlow", dependencies: ["VoiceCore"], swiftSettings: v5),
        .executableTarget(name: "VoiceFlowChecks", dependencies: ["VoiceCore", "VoiceFlow"], swiftSettings: v5),
        .executableTarget(name: "VoiceInput", dependencies: ["VoiceCore", "VoiceSpeech", "VoicePolish", "VoiceInsert", "VoiceUI", "VoiceStorage", "VoiceFlow", "VoiceAgent", "VoiceMedia"], swiftSettings: v5),
    ]
)
