// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "phonemirror",
  platforms: [.macOS(.v14)],
  dependencies: [
    .package(url: "https://github.com/tetratorus/lightpinky.git",
             revision: "378708c8a194e41dc575a249334d03c3aa5fcbf2"),
  ],
  targets: [
    .target(name: "PhoneMirrorKit"),
    .executableTarget(
      name: "phonemirror",
      dependencies: ["PhoneMirrorKit", .product(name: "LightpinkyCore", package: "lightpinky")],
      linkerSettings: [
        .unsafeFlags([
          "-F/Library/Developer/PrivateFrameworks",
          "-framework", "CoreDevice",
          "-Xlinker", "-rpath", "-Xlinker", "/Library/Developer/PrivateFrameworks",
        ]),
      ]
    ),
    .testTarget(name: "PhoneMirrorKitTests", dependencies: ["PhoneMirrorKit"]),
  ]
)
