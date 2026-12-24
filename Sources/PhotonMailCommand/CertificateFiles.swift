import ACME
import Foundation
import HTTPCore
import NetworkTransport
import PhotonMail

/// The PEM files with the server's certificate and private key.
///
/// The key stays in memory: nothing here uses the Keychain. No message has anything that is in the
/// files, or an error of a library that may repeat it.
struct CertificateFiles: Sendable {
    enum Problem: Error, Hashable, CustomStringConvertible {
        enum Reason: Hashable {
            case file(ConfigurationFile.Problem)
            case noCertificate
            case keyInCertificateFile
            case unusableKey
            case otherKey
            case notYetValid(Date)
            case expired(Date)
            /// The certificate isn't for this name from the configuration.
            case otherName(String)
            case unusable
        }

        case certificate(path: String, Reason)
        case privateKey(path: String, Reason)

        var description: String {
            switch self {
            case .certificate(let path, let reason): "certificate \(CheckReport.shown(path)): \(Self.words(reason))"
            case .privateKey(let path, let reason): "private key \(CheckReport.shown(path)): \(Self.words(reason))"
            }
        }

        private static func words(_ reason: Reason) -> String {
            switch reason {
            case .file(let problem): "\(problem)"
            case .noCertificate: "there is no certificate in PEM form in this file, or it is damaged"
            case .keyInCertificateFile: "this file has a private key in it too; keep that only in a file of its own"
            case .unusableKey: "this must be one private key in PEM form, without a password: EC P-256 or RSA with 2048 bits"
            case .otherKey: "it doesn't belong to the first certificate in the other file"
            case .notYetValid(let date): "it is valid only from \(date)"
            case .expired(let date): "it was valid until \(date)"
            case .otherName(let name): "it isn't for the name \(CheckReport.shown(name)), which is in the configuration"
            case .unusable: "the system can't use it for TLS"
            }
        }
    }

    /// What is in the files.
    struct Contents: Sendable, Equatable {
        let certificate: [UInt8]
        let privateKey: [UInt8]
    }

    struct Loaded: Sendable {
        let contents: Contents
        let identity: TLSIdentity
        let notAfter: Date
    }

    /// How often ``watch(for:inUse:clock:report:)`` looks at the files. A renewal comes weeks before the
    /// old certificate ends, so this only has to be soon enough for somebody who waits for it.
    static let interval = Duration.seconds(60)

    let certificatePath: String
    let privateKeyPath: String
    let names: [String]
    let now: @Sendable () -> Date

    /// - Parameter configurationPath: Paths that aren't absolute start at its folder.
    init(
        _ paths: MailConfiguration.Listening.TLSFiles, besides configurationPath: String, names: [String],
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let folder = configurationPath.lastIndex(of: "/").map { String(configurationPath[...$0]) } ?? ""
        certificatePath = paths.certificate.hasPrefix("/") ? paths.certificate : folder + paths.certificate
        privateKeyPath = paths.privateKey.hasPrefix("/") ? paths.privateKey : folder + paths.privateKey
        self.names = names
        self.now = now
    }

    func load() async throws(Problem) -> Loaded {
        try await blocking { () throws(Problem) in try identity(of: try read()) }
    }

    /// Looks at the files again and again, and gives `store` a new certificate if there is one. New
    /// connections use it, and open ones go on. If the files can't be used, the old one stays, and
    /// `report` is told once. The two files aren't replaced in the same moment, so this can pass.
    func watch<C: Clock>(
        for store: TLSIdentityStore, inUse first: Loaded, clock: C, report: @Sendable (String) -> Void
    ) async where C.Duration == Duration {
        var inUse = first.contents
        var reported: Problem?
        while (try? await clock.sleep(for: Self.interval)) != nil {
            do throws(Problem) {
                // `nil` if nothing has changed.
                let new = try await blocking { [inUse] () throws(Problem) -> Loaded? in
                    let contents = try read()
                    return contents == inUse ? nil : try identity(of: contents)
                }
                reported = nil
                guard let new else { continue }
                store.replace(with: new.identity)
                inUse = new.contents
                report("new connections use the new certificate, valid until \(new.notAfter)")
            } catch {
                if error != reported { report("the old certificate stays in use, because the new files can't be used: \(error)") }
                reported = error
            }
        }
    }

    // MARK: Blocking

    private func read() throws(Problem) -> Contents {
        let privateKey: [UInt8]
        do throws(ConfigurationFile.Problem) { privateKey = try ConfigurationFile.load(privateKeyPath, isSecret: true) }
        catch { throw .privateKey(path: privateKeyPath, .file(error)) }
        do throws(ConfigurationFile.Problem) {
            return Contents(certificate: try ConfigurationFile.load(certificatePath), privateKey: privateKey)
        } catch {
            throw .certificate(path: certificatePath, .file(error))
        }
    }

    private func identity(of contents: Contents) throws(Problem) -> Loaded {
        func wrong(_ reason: Problem.Reason) -> Problem { .certificate(path: certificatePath, reason) }
        guard let blocks = try? PEM.decodeAll(String(decoding: contents.certificate, as: UTF8.self)) else { throw wrong(.noCertificate) }
        // Others may read this file.
        guard !blocks.contains(where: { $0.label.hasSuffix("PRIVATE KEY") }) else { throw wrong(.keyInCertificateFile) }
        let chain = blocks.filter { $0.label == "CERTIFICATE" }.map(\.der)
        guard let leaf = chain.first, let info = try? CertificateInfo(der: leaf) else { throw wrong(.noCertificate) }

        let crypto = ACMECrypto.platform
        guard let key = try? crypto.importKey(pem: String(decoding: contents.privateKey, as: UTF8.self)) else {
            throw .privateKey(path: privateKeyPath, .unusableKey)
        }
        guard key.subjectPublicKeyInfo == info.subjectPublicKeyInfo else { throw .privateKey(path: privateKeyPath, .otherKey) }
        let now = now()
        guard info.notBefore <= now else { throw wrong(.notYetValid(info.notBefore)) }
        guard now < info.notAfter else { throw wrong(.expired(info.notAfter)) }
        if let name = names.first(where: { !Self.isCovered($0, by: info.names) }) { throw wrong(.otherName(name)) }
        guard let identity = try? crypto.makeTLSIdentity(key: key, chain: chain) else { throw wrong(.unusable) }
        return Loaded(contents: contents, identity: identity, notAfter: info.notAfter)
    }

    /// Whether a mail server's certificate (DER) is for its name. This looks at nothing else in it.
    static func isCertificate(_ certificate: [UInt8], for name: String) -> Bool {
        (try? CertificateInfo(der: certificate)).map { isCovered(name.lowercased(), by: $0.names) } ?? false
    }

    /// `*` stands for exactly one part, the first (RFC 9525 section 6.3).
    static func isCovered(_ name: String, by certificateNames: [String]) -> Bool {
        let parent = name.firstIndex(of: ".").map { name[$0...] }
        return certificateNames.contains { other in
            let other = other.lowercased()
            return other == name || (other.hasPrefix("*.") && other.dropFirst() == parent)
        }
    }
}
