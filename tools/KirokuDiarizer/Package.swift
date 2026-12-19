// swift-tools-version: 6.1
//
// Kiroku の話者分離を受け持つ補助ツール。
// FluidAudio（Core ML、Mac の中だけで処理）に依存するので、アプリ本体とは別にビルドし、
// build.sh が Kiroku.app/Contents/Helpers/ に入れる。
import PackageDescription

let package = Package(
    name: "KirokuDiarizer",
    platforms: [.macOS(.v14)],
    dependencies: [
        // 話者分離だけを使う。TTS や文字の正規化（大きなバイナリ）は入れない。
        .package(url: "https://github.com/FluidInference/FluidAudio.git", revision: "5be40c5efd544dfa8dcc6feea22c8068e5a10763", traits: ["Diarizer"]),
    ],
    targets: [
        .executableTarget(
            name: "kiroku-diarize",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
