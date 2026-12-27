// swift-tools-version: 6.2
import PackageDescription
import Foundation

let buildProfile = ProcessInfo.processInfo.environment["RILL_BUILD_PROFILE"] ?? "full"
precondition(
  ["full", "no-mlx", "domain-tests"].contains(buildProfile),
  "Unsupported RILL_BUILD_PROFILE: \(buildProfile)"
)
let domainTests = buildProfile == "domain-tests"
let noMLX = buildProfile == "no-mlx"
let domainDependencies: [Package.Dependency] = [
  .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1"),
  .package(
    url: "https://github.com/mattt/swift-toml.git",
    exact: "2.3.1"
  ),
  .package(
    url: "https://github.com/MacPaw/OpenAI.git",
    exact: "0.6.1"
  ),
]

let appDependencies: [Package.Dependency] = [
  .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.11.0")
]

let mlxDependencies: [Package.Dependency] = [
  // swift-transformers 1.4 caps swift-crypto below 5. Keep Apple's fixed
  // release tag until its version range includes it (GHSA-jwv7-rv4f-rff2).
  .package(url: "https://github.com/apple/swift-crypto.git", revision: "refs/tags/5.0.3"),
  .package(
    url: "https://github.com/Blaizzy/mlx-audio-swift.git",
    exact: "0.2.2"
  ),
  .package(
    url: "https://github.com/huggingface/swift-huggingface.git",
    exact: "1.0.2"
  ),
  .package(
    url: "https://github.com/ml-explore/mlx-swift.git",
    exact: "0.33.1"
  ),
  // Rill uses the MLX APIs directly and does not build the optional
  // MLXFoundationModels adapter.
  .package(
    url: "https://github.com/ml-explore/mlx-swift-lm.git",
    exact: "3.33.0",
    traits: []
  ),
  .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"),
]

let packageDependencies: [Package.Dependency] =
  domainTests
  ? domainDependencies
  : noMLX
    ? domainDependencies + appDependencies
    : domainDependencies + appDependencies + mlxDependencies

let package = Package(
  name: "RillMacOS",
  defaultLocalization: "en",
  platforms: [.macOS(.v26)],
  products: [
    .executable(name: "RillApp", targets: ["RillApp"]),
    .executable(name: "RillSpeechWorker", targets: ["RillSpeechWorker"]),
    .executable(name: "RillInputMethod", targets: ["RillInputMethod"]),
  ],
  dependencies: packageDependencies,
  targets: [
    .target(name: "RillCore"),
    .target(name: "CRime", linkerSettings: [.linkedLibrary("dl")]),
    .target(name: "RillInputMethodContracts"),
    .target(
      name: "RillInputMethodIPC", dependencies: ["RillInputMethodContracts"],
      linkerSettings: [.linkedFramework("Security")]),
    .target(
      name: "RillInputMethodKit", dependencies: ["CRime", "RillInputMethodContracts", "RillInputMethodIPC"],
      linkerSettings: [.linkedFramework("InputMethodKit"), .linkedFramework("Carbon")]),
    .executableTarget(name: "RillInputMethod", dependencies: ["RillInputMethodKit", "RillInputMethodContracts"]),
    .target(name: "RillSpeechContracts", dependencies: ["RillCore"]),
    .target(
      name: "RillPlatform",
      dependencies: [
        "RillInputMethodContracts",
        "RillCore",
        .product(name: "TOML", package: "swift-toml"),
      ],
      resources: [.copy("Resources/BuiltinWorkflows")],
      linkerSettings: [
        .linkedFramework("Security")
      ]
    ),
    .target(
      name: "RillProviders",
      dependencies: [
        "RillSpeech",
        "RillSpeechContracts",
        "RillCore",
        .product(name: "OpenAI", package: "OpenAI"),
      ]
    ),
    .target(
      name: "RillMLXRuntime",
      dependencies: [
        "RillSpeechContracts",
        "RillCore",
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
        .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
        .product(name: "MLXAudioTTS", package: "mlx-audio-swift"),
        .product(name: "MLXAudioVAD", package: "mlx-audio-swift"),
        .product(name: "MLX", package: "mlx-swift"),
        .product(name: "MLXNN", package: "mlx-swift"),
        .product(name: "MLXEmbedders", package: "mlx-swift-lm"),
        .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
        .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
        .product(name: "Tokenizers", package: "swift-transformers"),
        .product(name: "HuggingFace", package: "swift-huggingface"),
      ]
    ),
    .target(name: "RillRecords", dependencies: ["RillCore"]),
    .target(name: "RillKnowledge", dependencies: ["RillCore"]),
    .target(name: "RillSpeech", dependencies: ["RillCore", "RillSpeechContracts"]),
    .target(name: "RillClipboard", dependencies: ["RillCore", "RillPlatform", "RillRecords"]),
    .target(name: "RillWorkflows", dependencies: ["RillCore", "RillRecords", "RillKnowledge"]),
    .target(
      name: "RillPersistence",
      dependencies: ["RillCore", .product(name: "GRDB", package: "GRDB.swift")],
      linkerSettings: [
        .linkedLibrary("sqlite3")
      ]
    ),
    .target(
      name: "RillUI",
      dependencies: ["RillInputMethodContracts", "RillInputMethodIPC", "RillCore", "RillWorkflows", "RillRecords", "RillKnowledge"],
      resources: [.process("Resources")]),
    .executableTarget(
      name: "RillApp",
      dependencies: [
        .product(name: "Sparkle", package: "Sparkle"),
        "RillClipboard",
        "RillSpeechContracts",
        "RillCore",
        "RillPlatform",
        "RillProviders",
        "RillWorkflows", "RillRecords", "RillKnowledge", "RillSpeech",
        "RillPersistence",
        "RillUI",
      ],
      resources: [
        .process("Resources/Localizable.xcstrings"),
        .process("Resources/RillMenuBarTemplate.pdf"),
        .process("Resources/RillMenuBarRecordsTemplate.pdf"),
        .copy("Resources/WorkflowTemplates"),
      ],
      linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
    ),
    .executableTarget(
      name: "RillSpeechWorker",
      dependencies: [
        "RillSpeechContracts",
        "RillMLXRuntime",
      ]
    ),
    .target(
      name: "RillDomainTestSupport",
      dependencies: ["RillCore", "RillWorkflows", "RillRecords", "RillKnowledge", "RillSpeech", "RillPlatform"],
      path: "Tests/RillDomainTestSupport"),
    .target(
      name: "RillTestSupport",
      dependencies: ["RillCore", "RillWorkflows", "RillRecords", "RillKnowledge", "RillSpeech", "RillUI"],
      path: "Tests/RillTestSupport"),
    .testTarget(name: "RillKnowledgeTests", dependencies: ["RillKnowledge"]),
    .testTarget(name: "RillInputMethodTests", dependencies: ["RillInputMethodIPC", "RillInputMethodContracts", "RillInputMethodKit"]),
    .testTarget(name: "RillCoreTests", dependencies: ["RillCore"]),
    .testTarget(
      name: "RillPersistenceTests",
      dependencies: ["RillCore", "RillPersistence"]
    ),
    .testTarget(
      name: "RillRuntimeTests",
      dependencies: [
        "RillDomainTestSupport",
        "RillInputMethodContracts",
        "RillCore",
        "RillPersistence",
        "RillPlatform",
        "RillProviders",
        "RillWorkflows", "RillRecords", "RillKnowledge", "RillSpeech",
      ]
    ),
    .testTarget(
      name: "RillQualityEvaluations",
      dependencies: ["RillCore", "RillProviders", "RillPlatform"],
      path: "Evals/RillQualityEvaluations"),
    .testTarget(
      name: "RillProvidersTests",
      dependencies: [
        .product(name: "OpenAI", package: "OpenAI"),
        "RillSpeech", "RillWorkflows",
        "RillSpeechContracts",
        "RillCore",
        "RillPlatform",
        "RillProviders",
      ]
    ),
    .testTarget(
      name: "RillMLXRuntimeTests",
      dependencies: [
        "RillSpeechContracts",
        "RillCore",
        "RillMLXRuntime",
      ]
    ),
    .testTarget(
      name: "RillPlatformTests",
      dependencies: ["RillCore", "RillInputMethodContracts", "RillPlatform"]
    ),
    .testTarget(
      name: "RillUITests",
      dependencies: [
        "RillTestSupport", "RillDomainTestSupport", "RillInputMethodContracts", "RillInputMethodIPC", "RillCore", "RillPlatform", "RillWorkflows",
        "RillRecords", "RillKnowledge", "RillUI",
      ]
    ),
    .testTarget(
      name: "RillAppTests",
      dependencies: [
        "RillTestSupport", "RillDomainTestSupport", "RillPersistence", "RillUI",
        "RillClipboard",
        "RillSpeechContracts",
        "RillApp",
        "RillCore",
        "RillPlatform",
        "RillProviders",
        "RillWorkflows", "RillRecords", "RillKnowledge", "RillSpeech",
      ],
      // Older SwiftBuild test bundles need an explicit runpath to the adjacent Sparkle framework.
      linkerSettings: ProcessInfo.processInfo.environment["RILL_SWIFTPM_PROVIDES_TEST_RPATH"] == "1"
        ? [] : [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@loader_path/../../.."])]
    ),
  ]
)

// Scope the warning gate to this package. SwiftBuild otherwise forwards a global
// -Xswiftc flag into dependencies alongside its incompatible -suppress-warnings.
for target in package.targets {
  target.swiftSettings = (target.swiftSettings ?? []) + [.treatAllWarnings(as: .error)]
}

// Fast tests use this same manifest and lock, never a parallel dependency graph.
if domainTests {
  let excluded: Set<String> = [
    "RillApp", "RillUI", "RillSpeechWorker", "RillMLXRuntime", "RillTestSupport",
    "RillAppTests", "RillUITests", "RillMLXRuntimeTests", "RillPlatformTests",
    "RillInputMethod", "RillInputMethodKit", "RillInputMethodTests", "CRime",
  ]
  package.targets.removeAll { excluded.contains($0.name) }
  package.products = []
} else if noMLX {
  let excluded: Set<String> = [
    "RillSpeechWorker", "RillMLXRuntime", "RillMLXRuntimeTests",
  ]
  package.targets.removeAll { excluded.contains($0.name) }
  package.products.removeAll { $0.name == "RillSpeechWorker" }
}
