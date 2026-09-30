// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "stream_audio_darwin",
    platforms: [
        .iOS("15.0"),
        .macOS("12.0")
    ],
    products: [
        .library(name: "stream-audio-darwin", targets: ["stream_audio_darwin"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(name: "StreamAudioOpus",
            exclude: ["vendor-manifest.json", "sources.cmake", "vendor/COPYING", "vendor/AUTHORS", "ogg-vendor-manifest.json", "ogg_sources.cmake", "ogg_vendor/libogg-1.3.6/COPYING", "ogg_vendor/opusfile-0.12/COPYING", "ogg_vendor/opusfile-0.12/AUTHORS"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("vendor/include"), .headerSearchPath("vendor"),
                .headerSearchPath("vendor/celt"), .headerSearchPath("vendor/silk"),
                .headerSearchPath("vendor/silk/float"), .headerSearchPath("vendor/dnn"),
                .headerSearchPath("ogg_vendor/libogg-1.3.6/include"), .headerSearchPath("ogg_vendor/opusfile-0.12/include"),
                .define("OPUS_BUILD"), .define("VAR_ARRAYS"), .define("DISABLE_DEBUG_FLOAT"), .define("ENABLE_HARDENING")
            ]),
        .target(
            name: "stream_audio_darwin",
            dependencies: [
                "StreamAudioOpus",
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            resources: [
                // If your plugin requires a privacy manifest, for example if it collects user
                // data, update the PrivacyInfo.xcprivacy file to describe your plugin's
                // privacy impact, and then uncomment these lines. For more information, see
                // https://developer.apple.com/documentation/bundleresources/privacy_manifest_files
                // .process("PrivacyInfo.xcprivacy"),

                // If you have other resources that need to be bundled with your plugin, refer to
                // the following instructions to add them:
                // https://developer.apple.com/documentation/xcode/bundling-resources-with-a-swift-package
            ]
        )
    ]
)
