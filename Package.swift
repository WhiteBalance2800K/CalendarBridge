// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CalendarBridge",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "calendarbridge", targets: ["CalendarBridge"])],
    targets: [
        .target(name: "CalendarBridgeCore"),
        .executableTarget(name: "CalendarBridge", dependencies: ["CalendarBridgeCore"]),
        .executableTarget(name: "CommandHarness", dependencies: ["CalendarBridgeCore"], path: "Tests/Fixtures/CommandHarness"),
        .testTarget(name: "CalendarBridgeCoreTests", dependencies: ["CalendarBridgeCore", "CommandHarness"])
    ]
)
