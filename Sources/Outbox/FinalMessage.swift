import HTTPCore
import MailCore

/// The exact bytes of a message with its envelope, and the hash of both. Nothing can change it, and the
/// hash is always made from the bytes that are in it.
struct FinalMessage: Sendable {
    /// How much is written, hashed or read before other tasks get a turn.
    static let pieceSize = 64 * 1024

    let sender: EmailAddress
    /// To, Cc and then Bcc.
    let recipients: [EmailAddress]
    let bytes: ByteBuffer
    let digest: MessageDigest

    init(sender: EmailAddress, recipients: [EmailAddress], bytes: ByteBuffer) async {
        self.sender = sender
        self.recipients = recipients
        self.bytes = bytes
        digest = await MessageDigest(sender: sender, recipients: recipients, bytes: bytes)
    }

    /// Writes the whole message.
    ///
    /// - Parameter contents: one for each attachment, in the same order.
    init(_ writer: MessageWriter, contents: [ByteBuffer]) async throws(MessageError) {
        var writer = writer
        var bytes = ByteBuffer(capacity: writer.size)
        var step = try writer.start(into: &bytes)
        while case .attachment(let index) = step {
            guard index < contents.count else { throw .attachmentSizeMismatch(index: index) }
            for piece in Self.pieces(of: contents[index]) {
                try contents[index].withSpan(of: piece) { span throws(MessageError) in try writer.write(span, into: &bytes) }
                await Task.yield()
            }
            step = try writer.endAttachment(into: &bytes)
        }
        await self.init(sender: writer.envelopeSender, recipients: writer.envelopeRecipients, bytes: bytes)
    }

    static func pieces(of bytes: ByteBuffer) -> some Sequence<ByteView> {
        stride(from: bytes.readerIndex, to: bytes.writerIndex, by: pieceSize).lazy.map { start in
            ByteView(offset: start, length: min(pieceSize, bytes.writerIndex - start))
        }
    }
}

extension MessageDigest {
    /// SHA-256 of the envelope and the message. Each part has its length before it, so no two different
    /// messages give the same input:
    ///
    ///     "photonmail-message-1", sender, number of recipients, each recipient, message
    ///
    /// An address is the part before the `@` and the domain, each with its length. A number has 8 bytes.
    init(sender: EmailAddress, recipients: [EmailAddress], bytes: ByteBuffer) async {
        var hasher = MessageHasher()
        hasher.add(Array("photonmail-message-1".utf8))
        hasher.add(sender)
        hasher.add(count: recipients.count)
        for recipient in recipients { hasher.add(recipient) }
        hasher.add(count: bytes.readableBytes)
        for piece in FinalMessage.pieces(of: bytes) {
            bytes.withSpan(of: piece) { hasher.add($0) }
            await Task.yield()
        }
        self.init(hasher.finish())
    }
}

/// SHA-256 of bytes that come in pieces.
struct MessageHasher: Sendable {
    private var state = SHA256.initial
    /// Bytes in `state`.
    private var count = 0
    /// Fewer than 64 bytes between calls.
    private var pending: [UInt8] = []

    mutating func add(_ bytes: Span<UInt8>) {
        pending.reserveCapacity(pending.count + bytes.count)
        for index in bytes.indices { pending.append(bytes[index]) }
        compress()
    }

    mutating func add(_ bytes: [UInt8]) {
        pending += bytes
        compress()
    }

    mutating func add(count number: Int) {
        add(stride(from: 56, through: 0, by: -8).map { UInt8(truncatingIfNeeded: number >> $0) })
    }

    mutating func add(_ address: EmailAddress) {
        for part in [address.localPart, address.domain] {
            add(count: part.count)
            add(part)
        }
    }

    func finish() -> SIMD8<UInt32> { SHA256.digest(pending, continuing: state, after: count) }

    private mutating func compress() {
        let whole = pending.count / 64 * 64
        for start in stride(from: 0, to: whole, by: 64) { state = SHA256.compress(pending, at: start, into: state) }
        pending.removeFirst(whole)
        count += whole
    }
}
