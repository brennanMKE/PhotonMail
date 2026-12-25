// swift-tools-version: 6.4
// Targets follow docs/PLAN.md section 3. The edges between them are part of the security design:
// change the plan before changing them.

import PackageDescription

// Programs built with Swift 6.4.0 crash (issue #0056).
#if compiler(<6.4.2)
#error("PhotonMail needs Swift 6.4.2 or later, such as in Xcode 27.2: programs built with an older one crash")
#endif

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("ExistentialAny"),
]

func photon(_ product: String) -> Target.Dependency {
    .product(name: product, package: "PhotonHTTP")
}

func library(_ name: String, _ dependencies: [Target.Dependency] = [], linking: [LinkerSetting] = []) -> Target {
    .target(name: name, dependencies: dependencies, swiftSettings: swiftSettings, linkerSettings: linking)
}

func tests(_ name: String, _ dependencies: [Target.Dependency] = []) -> Target {
    .testTarget(
        name: "\(name)Tests",
        dependencies: [.target(name: name)] + dependencies,
        swiftSettings: swiftSettings)
}

let package = Package(
    name: "PhotonMail",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "PhotonMail", targets: ["PhotonMail"]),
        .executable(name: "photonmail", targets: ["PhotonMailCommand"]),
    ],
    traits: [
        .trait(name: "OpenSSL", description: "TLS on Linux with the OpenSSL of the system. Off for static builds. Does nothing on macOS."),
        .default(enabledTraits: ["OpenSSL"]),
    ],
    dependencies: [
        // HTTP/1.1 only.
        // A revision, only on this branch: `OpenIDConnect` is in no release yet. Don't merge this before it is (#0054).
        .package(url: "https://github.com/brennanMKE/PhotonHTTP.git", revision: "06128945848a7cadb7db66444de94e062ece1021", traits: [
            .trait(name: "OpenSSL", condition: .when(traits: ["OpenSSL"])),
        ]),
    ],
    targets: [
        // iconv is a separate system library on macOS and part of the C library on Linux.
        library("MailCore", [photon("HTTPCore")], linking: [.linkedLibrary("iconv", .when(platforms: [.macOS]))]),
        library("MailTransport", ["MailCore", photon("HTTPCore"), photon("NetworkTransport")]),
        library("IMAP", ["MailCore", "MailTransport"]),
        library("Policy", ["MailCore"]),
        // AccessLog only for writing a time as UTC.
        library("AuditLog", ["MailCore", photon("HTTPCore"), photon("AccessLog")]),
        library("Outbox", ["MailCore", "Policy", "AuditLog", photon("HTTPCore")]),
        // Imports Outbox, never the reverse: Outbox alone can create an approved message.
        library("SMTP", ["MailCore", "MailTransport", "Outbox"]),
        // No Outbox here, so agent code can't reach the approval functions.
        library("AgentInterface", ["MailCore", "Policy", photon("HTTPCore")]),
        // The only target that connects the parts. The only one with OpenIDConnect too, so nothing else can sign anybody in.
        library("PhotonMail", [
            "MailCore", "MailTransport", "IMAP", "SMTP", "Policy", "Outbox", "AuditLog", "AgentInterface",
            photon("HTTPCore"), photon("OpenIDConnect"), photon("Auth"),
        ]),
        // Not named "photonmail": it would collide with PhotonMail on a case-insensitive disk.
        .executableTarget(
            name: "PhotonMailCommand",
            // ACME only for reading PEM files: on macOS, NetworkTransport reads only PKCS#12.
            dependencies: [
                "PhotonMail", photon("HTTPCore"), photon("HTTP1"), photon("HTTPServer"), photon("NetworkTransport"), photon("ACME"),
            ],
            swiftSettings: swiftSettings),
        // Benchmarks, for development only: not a product. See docs/benchmarks/README.md.
        .executableTarget(
            name: "MailBench",
            dependencies: ["MailCore", "AgentInterface", "PhotonMail", photon("HTTPCore"), photon("HTTP1"), photon("HTTPServer"), photon("NetworkTransport")],
            swiftSettings: swiftSettings),
        library("MailTestSupport", ["MailCore", "MailTransport", photon("HTTPCore"), photon("HTTPTestSupport")]),

        tests("MailCore", ["MailTestSupport", photon("HTTPTestSupport")]),
        tests("MailTransport", ["MailTestSupport", photon("HTTPTestSupport"), photon("NetworkTransport")]),
        tests("IMAP", ["MailTestSupport"]),
        tests("Policy"),
        tests("AuditLog", ["MailTestSupport"]),
        tests("Outbox", ["MailTestSupport"]),
        tests("SMTP", ["MailTestSupport", "Outbox", "AuditLog", "Policy"]),
        tests("AgentInterface", ["MailTestSupport", photon("HTTPCore")]),
        tests("PhotonMail", [
            "AgentInterface", "MailCore", "MailTestSupport", "Outbox", photon("HTTP1"), photon("HTTPServer"), photon("HTTPTestSupport"),
            // For the identity provider that tests invent: it signs with keys that exist only in memory.
            photon("ACME"), photon("Auth"), photon("NetworkTransport"), photon("OpenIDConnect"),
        ]),
        tests("PhotonMailCommand", ["AgentInterface", "IMAP", "MailTransport", "MailTestSupport", photon("HTTP1"), photon("HTTPServer"), photon("HTTPTestSupport"), photon("NetworkTransport")]),
        tests("MailTestSupport", [photon("HTTPTestSupport")]),
    ],
    swiftLanguageModes: [.v6]
)
