package import HTTPCore
import MailCore
package import MailTransport

/// A command for an SMTP server. There are no others, and no way to give the text of one.
///
/// The values check themselves when they are made, so any command that exists is safe to send.
package enum Command: Sendable, Equatable {
    /// `EHLO`
    case hello(ClientName)
    /// `AUTH PLAIN` (RFC 4954 and 4616).
    case authenticate(Credentials)
    /// `MAIL FROM`, with the size if the server wants it (RFC 1870), and `SMTPUTF8` (RFC 6531).
    case sender(EnvelopeAddress, size: Int?, isUTF8: Bool)
    /// `RCPT TO`
    case recipient(EnvelopeAddress)
    case data
    case quit

    /// Longest line without extensions (RFC 5321 section 4.5.3.1.4), with its CRLF.
    private static let lineLimit = 512

    /// The bytes. If there are two pieces, the second waits for the server's `334`.
    /// They can hold a password.
    package var pieces: [ByteBuffer] {
        switch self {
        case .hello(let name): [Self.line("EHLO \(name.text)")]
        case .authenticate(let credentials):
            Self.authentication(String(decoding: credentials.plainResponse, as: UTF8.self))
        case .sender(let address, let size, let isUTF8):
            [Self.line("MAIL FROM:<\(address.text)>" + (size.map { " SIZE=\($0)" } ?? "") + (isUTF8 ? " SMTPUTF8" : ""))]
        case .recipient(let address): [Self.line("RCPT TO:<\(address.text)>")]
        case .data: [Self.line("DATA")]
        case .quit: [Self.line("QUIT")]
        }
    }

    /// RFC 4954 section 4: an answer that makes the line too long goes on a line of its own.
    private static func authentication(_ response: String) -> [ByteBuffer] {
        let whole = line("AUTH PLAIN \(response)")
        return whole.readableBytes <= lineLimit ? [whole] : [line("AUTH PLAIN"), line(response)]
    }

    private static func line(_ text: String) -> ByteBuffer { ByteBuffer(bytes: Array(text.utf8) + [0x0D, 0x0A]) }
}

/// What the client calls itself in `EHLO`.
///
/// The server usually writes it into the message's `Received` header, where every recipient can read
/// it. So the default says nothing about this machine. A server may not refuse mail because the name
/// doesn't match the connection (RFC 5321 section 4.1.4), and the login says who is sending.
package struct ClientName: Sendable, Equatable {
    /// `[127.0.0.1]`, an address literal (RFC 5321 section 4.1.3), which is the form for a client
    /// without a domain name. `localhost` isn't a full domain name, and some servers refuse it.
    package static let anonymous = ClientName(checked: "[127.0.0.1]")

    package let text: String

    private init(checked text: String) { self.text = text }

    /// `text` is an ASCII domain name such as `mail.example.com`, or an address literal such as
    /// `[192.0.2.1]` or `[IPv6:2001:db8::1]`.
    package init(_ text: String) throws(CommandValueError) {
        guard !text.isEmpty else { throw .empty }
        guard text.utf8.count <= DomainCheck.limit else { throw .tooLong(limit: DomainCheck.limit) }
        guard DomainCheck.isValid(Array(text.utf8), allowsUTF8: false) else { throw .malformed }
        self.text = text
    }
}

/// An address that is safe between `<` and `>`: no quotes, spaces, brackets or control characters.
package struct EnvelopeAddress: Sendable, Hashable {
    /// RFC 5321 section 4.5.3.1.
    static let localPartLimit = 64
    static let limit = 254

    package let text: String
    package let needsSMTPUTF8: Bool

    /// Checks the address itself, although whoever made the message did so too.
    init?(_ address: EmailAddress) {
        guard address.localPart.count <= Self.localPartLimit, address.localPart.count + 1 + address.domain.count <= Self.limit,
              address.localPart.split(separator: 0x2E, omittingEmptySubsequences: false).allSatisfy({ atom in
                  !atom.isEmpty && atom.allSatisfy(Self.isAtomCharacter)
              }),
              DomainCheck.isValid(address.domain, allowsUTF8: true),
              // Refuses invalid UTF-8, and characters that can't be seen.
              let mailbox = try? OutgoingMailbox(address: address) else { return nil }
        text = mailbox.address.description
        needsSMTPUTF8 = mailbox.needsSMTPUTF8
    }

    /// RFC 5321 `atext`, and the bytes of non-ASCII characters (RFC 6531).
    private static func isAtomCharacter(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x80...0xFF: true
        // ! # $ % & ' * + - / = ? ^ _ ` { | } ~
        case 0x21, 0x23...0x27, 0x2A, 0x2B, 0x2D, 0x2F, 0x3D, 0x3F, 0x5E...0x60, 0x7B...0x7E: true
        default: false
        }
    }
}

/// Who a message is from and who gets it, as the server is told. The message's own header isn't used.
///
/// **Only this module can make one,** and nothing is sent without one. The outbox will hand over
/// approved messages here, so no other code has a way to send.
package struct Envelope: Sendable, Equatable {
    /// More than a message may have by default (`MessageWriter.Limits`).
    package static let recipientLimit = 1000

    package let sender: EnvelopeAddress
    package let recipients: [EnvelopeAddress]
    /// The exact size of the message in bytes. A message of another size isn't sent.
    package let size: Int
    package let needsSMTPUTF8: Bool

    init(sender: EmailAddress, recipients: [EmailAddress], size: Int) throws(EnvelopeError) {
        guard let sender = EnvelopeAddress(sender) else { throw .badSender }
        guard !recipients.isEmpty else { throw .noRecipients }
        guard recipients.count <= Self.recipientLimit else { throw .tooManyRecipients(limit: Self.recipientLimit) }
        guard size > 0 else { throw .badSize }
        var checked: [EnvelopeAddress] = []
        var seen: Set<String> = []
        for (index, recipient) in recipients.enumerated() {
            guard let address = EnvelopeAddress(recipient) else { throw .badRecipient(index: index) }
            // As MessageWriter compares them. A server may send two copies.
            guard seen.insert(address.text.lowercased()).inserted else { throw .duplicateRecipient(index: index) }
            checked.append(address)
        }
        self.sender = sender
        self.recipients = checked
        self.size = size
        needsSMTPUTF8 = sender.needsSMTPUTF8 || checked.contains(where: \.needsSMTPUTF8)
    }
}

/// Why an ``Envelope`` can't be made. Holds no address.
package enum EnvelopeError: Error, Sendable, Equatable {
    case badSender
    case badRecipient(index: Int)
    case duplicateRecipient(index: Int)
    case noRecipients
    case tooManyRecipients(limit: Int)
    case badSize
}

enum DomainCheck {
    /// RFC 5321 section 4.5.3.1.2.
    static let limit = 255

    static func isValid(_ domain: [UInt8], allowsUTF8: Bool) -> Bool {
        guard !domain.isEmpty, domain.count <= limit else { return false }
        if domain.first == 0x5B { return isLiteral(domain) }
        let labels = domain.split(separator: 0x2E, omittingEmptySubsequences: false)
        // Four numbers without brackets are an address, not a name.
        guard let last = labels.last, !last.allSatisfy(isDigit) else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.first != 0x2D && label.last != 0x2D && label.allSatisfy { byte in
                isDigit(byte) || (0x61...0x7A).contains(byte | 0x20) && byte < 0x80 || byte == 0x2D || byte >= 0x80 && allowsUTF8
            }
        }
    }

    /// `[192.0.2.1]` or `[IPv6:…]`. The server checks whether an IPv6 address makes sense.
    private static func isLiteral(_ domain: [UInt8]) -> Bool {
        guard domain.count > 2, domain.last == 0x5D else { return false }
        let inside = domain.dropFirst().dropLast()
        let prefix = Array("ipv6:".utf8)
        if inside.prefix(prefix.count).map({ (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 }) == prefix {
            let address = inside.dropFirst(prefix.count)
            return (2...45).contains(address.count) && address.contains(0x3A) && address.allSatisfy { byte in
                isDigit(byte) || (0x61...0x66).contains(byte | 0x20) || byte == 0x3A || byte == 0x2E
            }
        }
        let numbers = inside.split(separator: 0x2E, omittingEmptySubsequences: false)
        return numbers.count == 4 && numbers.allSatisfy { number in
            (1...3).contains(number.count) && number.allSatisfy(isDigit)
                && number.reduce(0) { $0 * 10 + Int($1 - 0x30) } <= 255
        }
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
}
