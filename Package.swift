// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "OpenBaoApprover", platforms: [.macOS(.v13)], products: [.executable(name: "OpenBaoApprover", targets: ["OpenBaoApprover"])], targets: [.target(name: "ApproverCore"), .executableTarget(name: "OpenBaoApprover", dependencies: ["ApproverCore"]), .testTarget(name: "ApproverCoreTests", dependencies: ["ApproverCore"])])
