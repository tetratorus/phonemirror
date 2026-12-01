// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "phonemirror",
  platforms: [.macOS(.v14)],
  dependencies: [
    .package(url: "https://github.com/tetratorus/lightpinky.git",
             revision: "5a5e424fc031792ac2fcd5cf9539b1db9fdba365"),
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
