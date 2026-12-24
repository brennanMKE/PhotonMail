package import HTTPCore
package import MailCore

/// One message, for as long as its folder keeps its UIDs. The account isn't part of it.
package struct MessageReference: Sendable, Hashable {
    package let folder: FolderName
    package let uidValidity: UInt32
    package let uid: UInt32

    package init(folder: FolderName, uidValidity: UInt32, uid: UInt32) {
        self.folder = folder
        self.uidValidity = uidValidity
        self.uid = uid
    }
}

/// Why something couldn't be read. The connection still works. Holds no text from the server.
package enum ReadingError: Error, Sendable, Equatable {
    /// The folder, message or part isn't there, or not any more.
    case notFound
    /// The folder's messages got new UIDs, so the reference is worthless. Search again.
    case folderRebuilt
    /// The server refused.
    case refused(FailureReason?)
    /// The message is too odd to take apart safely.
    case unreadable
    case tooLarge(limit: Int)
    /// More messages at once than allowed.
    case tooMany(limit: Int)
}

package struct FolderInfo: Sendable, Equatable {
    /// What the folder is for (RFC 6154).
    package enum Use: Sendable, Equatable { case inbox, all, archive, drafts, flagged, junk, sent, trash }

    package let name: FolderName
    package let delimiter: UInt8?
    package let use: Use?
}

/// Some of the messages that a search found, newest first.
package struct SearchPage: Sendable, Equatable {
    package let uidValidity: UInt32
    package let uids: [UInt32]
    /// Older ones were found too. Search again with `before` set to the last UID here.
    package let hasMore: Bool
}

/// A message without its content.
package struct MessageOverview: Sendable {
    package let reference: MessageReference
    /// The fields in ``Client/overviewFields``, read by this package. The server's own reading of the
    /// addresses isn't used, because it can differ from the one that permissions are checked with.
    package let header: HeaderBlock
    package let flags: [String]
    /// When the server received it, in seconds since 1970.
    package let received: Int64?
    package let size: UInt64?
}

/// A file in a message, as the message describes it.
package struct AttachmentInfo: Sendable, Equatable {
    /// Names it in ``Client/attachment(_:in:limit:check:receive:)``.
    package let number: [Int]
    /// Safe for saving, or `nil` if it has none.
    package let name: String?
    package let type: String
    /// Bytes, still encoded.
    package let encodedSize: UInt64
    package let isInline: Bool
}

package struct MessageText: Sendable {
    package struct Piece: Sendable, Equatable {
        /// It can hold control characters and direction marks, and HTML is as the sender wrote it.
        package let text: String
        package let isHTML: Bool
        package let isTruncated: Bool
        /// The character set isn't certain.
        package let isGuessed: Bool
    }

    package let overview: MessageOverview
    package let pieces: [Piece]
    package let attachments: [AttachmentInfo]
    /// The whole message was looked at. If not, text far behind a large attachment is missing.
    package let isComplete: Bool
    /// Ways in which other software may show the message differently.
    package let issues: MIMEIssues
}

/// The functions that agents' requests come down to. Each fetches only what it needs.
extension Client {
    package static var folderLimit: Int { 5000 }
    /// Most messages in one page or one list of overviews.
    package static var pageLimit: Int { 200 }
    /// Most messages that one search command covers. Even if each of them matches and none are neighbors, the
    /// answer is shorter than ``ResponseLimits/lineLength``.
    static var searchPart: UInt32 { 10_000 }
    /// Longest header read for an overview.
    package static var headerLimit: Int { 64 * 1024 }
    /// How much of a message is searched for its text.
    package static var textWindow: UInt32 { 512 * 1024 }

    package static var overviewFields: [String] {
        ["From", "Sender", "Reply-To", "To", "Cc", "Subject", "Date", "Message-ID", "In-Reply-To", "References"]
    }

    // MARK: Folders and searches

    /// Every folder that can be opened. Folders without a proper name are left out: a role can't name
    /// them.
    package nonisolated(nonsending) func folders() async throws -> [FolderInfo] {
        var folders: [FolderInfo] = []
        try await run(.list) { delivery in
            guard case .response(let response) = delivery, case .list(let folder) = response.content else { return }
            let attributes = Set(folder.attributes.map { response.text($0).lowercased() })
            guard attributes.isDisjoint(with: [#"\noselect"#, #"\nonexistent"#]),
                  let name = try? FolderName(folder.name, in: response.bytes, encoding: self.nameEncoding), let text = name.text else { return }
            guard folders.count < Self.folderLimit else { throw ReadingError.tooMany(limit: Self.folderLimit) }
            // A folder can have several. Those whose mail may be deleted come first, because moving mail there
            // needs more permission.
            let uses: [(String, FolderInfo.Use)] = [
                (#"\trash"#, .trash), (#"\junk"#, .junk), (#"\all"#, .all), (#"\archive"#, .archive), (#"\drafts"#, .drafts),
                (#"\flagged"#, .flagged), (#"\sent"#, .sent),
            ]
            let use = text == "INBOX" ? .inbox : uses.first { attributes.contains($0.0) }?.1
            folders.append(FolderInfo(name: name, delimiter: folder.delimiter, use: use))
        }
        return folders
    }

    private var nameEncoding: FolderName.Encoding { .modifiedUTF7 }

    /// The newest messages that match, at most `limit` of them.
    ///
    /// A large folder is searched in parts, from the newest message on, until there are enough.
    ///
    /// - Parameter before: only messages with a lower UID, for the next page.
    package nonisolated(nonsending) func search(
        _ keys: [SearchQuery.Key], in folder: FolderName, limit: Int, before: UInt32? = nil
    ) async throws -> SearchPage {
        guard limit > 0, limit <= Self.pageLimit else { throw ReadingError.tooMany(limit: Self.pageLimit) }
        let open = try await open(folder)
        var keys = keys
        if let before {
            guard before > 1 else { return SearchPage(uidValidity: open.uidValidity, uids: [], hasMore: false) }
            keys.append(.uids(try UIDSet([1...(before - 1)])))
        }
        var newest = NewestUIDs(limit: limit + 1, before: before ?? .max)
        var first = open.messageCount > Self.searchPart ? open.messageCount - Self.searchPart + 1 : 1
        // With the messages that came since the server gave the number.
        var last: UInt32?
        while true {
            let positions = first == 1 && last == nil ? nil : SearchQuery.Positions(first: first, last: last)
            try await run(.search(try SearchQuery(keys, at: positions))) { delivery in
                guard case .response(let response) = delivery else { return }
                switch response.content {
                case .search(let uids): newest.add(uids.lazy.filter { $0 > 0 }.map { $0...$0 })
                case .extendedSearch(let result): newest.add(result.all)
                default: break
                }
            }
            guard first > 1, newest.uids.count <= limit, case .open(let now) = session.state else { break }
            // When messages are deleted meanwhile, later ones move down, so some are seen twice but none is missed.
            let next = min(first - 1, now.messageCount)
            guard next > 0 else { break }
            last = next
            first = next > Self.searchPart ? next - Self.searchPart + 1 : 1
        }
        return SearchPage(uidValidity: open.uidValidity, uids: Array(newest.uids.prefix(limit)), hasMore: newest.uids.count > limit)
    }

    // MARK: Messages

    /// Overviews of these messages, in the order asked for. Messages that are gone are left out, and so
    /// are those with a header that can't be read.
    package nonisolated(nonsending) func overviews(
        of uids: [UInt32], in folder: FolderName, uidValidity: UInt32
    ) async throws -> [MessageOverview] {
        guard !uids.isEmpty else { return [] }
        guard uids.count <= Self.pageLimit else { throw ReadingError.tooMany(limit: Self.pageLimit) }
        _ = try await open(folder)
        let items: [FetchItem] = [.flags, .internalDate, .size, .section(try .fields(Self.overviewFields))]
        var found: [UInt32: MessageOverview] = [:]
        var sections = SectionCollector(limit: Self.headerLimit)
        try await run(.fetch(try UIDSet(uids), items, uidValidity: uidValidity)) { delivery in
            guard let (response, message, bytes) = sections.add(delivery), let uid = message.uid, let header = bytes.first ?? nil,
                  let block = Self.header(header) else { return }
            let reference = MessageReference(folder: folder, uidValidity: uidValidity, uid: uid)
            found[uid] = Self.overview(reference, block, message, response)
        }
        return uids.compactMap { found[$0] }
    }

    /// The text of a message and a list of its attachments, in one round trip once the folder is open.
    package nonisolated(nonsending) func text(
        of reference: MessageReference, preferring preference: MessageSummary.Preference = .plain, limit: Int
    ) async throws -> MessageText {
        _ = try await open(reference.folder)
        let reader = TextReader(preference: preference, limit: limit)
        var result: (message: FetchedMessage, response: Response)?
        let items: [FetchItem] = [.flags, .internalDate, .size, .structure, .section(.wholeMessage, range: 0..<Self.textWindow)]
        try await run(.fetch(try UIDSet([reference.uid...reference.uid]), items, uidValidity: reference.uidValidity)) { delivery in
            switch delivery {
            case .sectionStart: try reader.start()
            case .sectionPiece(let view, let buffer): try reader.add(view, from: buffer)
            case .response(let response):
                guard case .fetch(let message) = response.content, let section = message.sections.first else { return }
                if case .bytes(let view) = section.content {
                    try reader.start()
                    try reader.add(view, from: response.bytes)
                }
                result = (message, response)
            }
        }
        guard let result else { throw ReadingError.notFound }
        try reader.finish()
        guard let header = reader.header else { throw ReadingError.unreadable }
        let isComplete = reader.count < Int(Self.textWindow) || result.message.size == UInt64(reader.count)
        var attachments: [AttachmentInfo] = []
        if case .value(let structure) = result.message.structure { attachments = Self.attachments(in: structure, result.response) }
        return MessageText(
            overview: Self.overview(reference, header, result.message, result.response), pieces: reader.pieces, attachments: attachments,
            isComplete: isComplete, issues: reader.issues)
    }

    /// The attachments of a message, from its structure alone. None of its text is fetched.
    package nonisolated(nonsending) func attachments(
        of reference: MessageReference
    ) async throws -> (overview: MessageOverview, attachments: [AttachmentInfo]) {
        _ = try await open(reference.folder)
        let items: [FetchItem] = [.flags, .internalDate, .size, .structure, .section(try .fields(Self.overviewFields))]
        var sections = SectionCollector(limit: Self.headerLimit)
        var found: (MessageOverview, [AttachmentInfo])?
        try await run(.fetch(try UIDSet([reference.uid...reference.uid]), items, uidValidity: reference.uidValidity)) { delivery in
            guard let (response, message, bytes) = sections.add(delivery), case .value(let structure) = message.structure else { return }
            guard let header = (bytes.first ?? nil).flatMap(Self.header) else { throw ReadingError.unreadable }
            found = (Self.overview(reference, header, message, response), Self.attachments(in: structure, response))
        }
        guard let found else { throw ReadingError.unreadable }
        return found
    }

    /// Reads one attachment, giving its decoded bytes to `receive` in pieces. Returns whether they were
    /// damaged.
    ///
    /// - Parameters:
    ///   - number: from ``AttachmentInfo``.
    ///   - limit: most bytes to read, still encoded.
    ///   - check: gets the message and the attachment before any content is fetched. Throw to stop.
    package nonisolated(nonsending) func attachment(
        _ number: [Int], in reference: MessageReference, limit: Int,
        check: (MessageOverview, AttachmentInfo) throws -> Void, receive: nonisolated(nonsending) (ByteBuffer) async throws -> Void
    ) async throws -> Bool {
        _ = try await open(reference.folder)
        let uids = try UIDSet([reference.uid...reference.uid])
        let contentFields = ["Content-Type", "Content-Disposition", "Content-Transfer-Encoding"]
        let items: [FetchItem] = [
            .flags, .internalDate, .size, .structure, .section(try .fields(Self.overviewFields + contentFields)), .section(try .partHeader(number)),
        ]
        var sections = SectionCollector(limit: Self.headerLimit)
        var description: (overview: MessageOverview, info: AttachmentInfo, encoding: ContentTransferEncoding)?
        try await run(.fetch(uids, items, uidValidity: reference.uidValidity)) { delivery in
            guard let (response, message, bytes) = sections.add(delivery), case .value(let structure) = message.structure else { return }
            guard bytes.count == 2, let header = bytes[0].flatMap(Self.header) else { throw ReadingError.unreadable }
            guard let info = Self.attachments(in: structure, response).first(where: { $0.number == number }) else { throw ReadingError.notFound }
            // The only part of a message has no header of its own.
            let isOnlyPart = structure.parts.first?.isMultipart == false && number == [1]
            guard let own = isOnlyPart ? header : bytes[1].flatMap(Self.header) else { throw ReadingError.unreadable }
            description = (Self.overview(reference, header, message, response), info, ContentTransferEncoding(in: own))
        }
        guard let description else { throw ReadingError.notFound }
        guard description.info.encodedSize <= UInt64(limit) else { throw ReadingError.tooLarge(limit: limit) }
        try check(description.overview, description.info)

        var decoder = TransferDecoder(description.encoding.decoding)
        var count = 0
        var isFound = false
        func decode(_ view: ByteView, _ buffer: ByteBuffer) throws -> ByteBuffer {
            count += view.length
            // The server may have said less than it sends.
            guard count <= limit else { throw ReadingError.tooLarge(limit: limit) }
            var output = ByteBuffer(capacity: TransferDecoder.maximumOutput(for: view.length))
            buffer.withSpan(of: view) { decoder.decode($0, into: &output) }
            return output
        }
        try await run(.fetch(uids, [.section(try .part(number))], uidValidity: reference.uidValidity)) { delivery in
            switch delivery {
            case .sectionStart: isFound = true
            case .sectionPiece(let view, let buffer):
                let output = try decode(view, buffer)
                if !output.isEmpty { try await receive(output) }
            case .response(let response):
                guard case .fetch(let message) = response.content, case .bytes(let view)? = message.sections.first?.content else { return }
                isFound = true
                let output = try decode(view, response.bytes)
                if !output.isEmpty { try await receive(output) }
            }
        }
        guard isFound else { throw ReadingError.notFound }
        var rest = ByteBuffer()
        decoder.finish(into: &rest)
        if !rest.isEmpty { try await receive(rest) }
        return decoder.isDamaged || description.encoding.isUnknown
    }

    // MARK: Steps

    /// Opens the folder for reading, unless it is open like that already.
    nonisolated(nonsending) func open(_ name: FolderName) async throws -> Session.Folder {
        if case .open(let folder) = session.state, folder.name == name, !folder.isForChanging { return folder }
        try await run(.examine(name)) { _ in }
        guard case .open(let folder) = session.state else { throw ReadingError.refused(nil) }
        return folder
    }

    /// Runs a command that has to succeed.
    nonisolated(nonsending) func run(
        _ command: Command, _ receive: nonisolated(nonsending) (Delivery) async throws -> Void
    ) async throws {
        let result: CommandResult
        do { result = try await perform(command, receive) } catch CommandRefusal.folderRebuilt { throw ReadingError.folderRebuilt }
        switch (result.condition, result.reason) {
        case (.ok, _): return
        case (_, .notFound?): throw ReadingError.notFound
        case (_, let reason): throw ReadingError.refused(reason)
        }
    }

    private static func header(_ bytes: ByteBuffer) -> HeaderBlock? {
        guard !bytes.isEmpty else { return nil }
        var reader = WireReader(limits: .init(lineLength: bytes.readableBytes, blockSize: 0))
        _ = bytes.withReadableSpan { reader.append($0) }
        var parser = HeaderParser()
        do {
            while let line = try reader.nextLine() { if try parser.add(line, from: reader.buffer) { break } }
        } catch { return nil }
        return parser.header
    }

    private static func overview(
        _ reference: MessageReference, _ header: HeaderBlock, _ message: FetchedMessage, _ response: Response
    ) -> MessageOverview {
        MessageOverview(
            reference: reference, header: header, flags: (message.flags ?? []).map(response.text),
            received: message.internalDate.flatMap { InternalDate.seconds(response.text($0)) }, size: message.size)
    }

    // MARK: Attachments

    /// Every part but the containers and the plain text and HTML that make up the message. Parts inside
    /// an attached message belong to it and aren't listed.
    private static func attachments(in structure: BodyStructure, _ response: Response) -> [AttachmentInfo] {
        var hidden = [Bool](repeating: false, count: structure.parts.count)
        var found: [AttachmentInfo] = []
        for (index, part) in structure.parts.enumerated() {
            if let parent = part.parent { hidden[index] = hidden[parent] || !structure.parts[parent].isMultipart }
            guard !hidden[index], !part.isMultipart else { continue }
            guard let header = describe(part, response) else { continue }
            let type = ContentType(in: header)
            let disposition = ContentDisposition(in: header)
            let name = AttachmentName(disposition: disposition, type: type)?.forSaving
            let isText = type.matches("text", "plain") || type.matches("text", "html")
            // The same rule as in `MessageSummary`.
            let isOnlyPart = structure.parts.count == 1
            if isText, disposition?.kind != .attachment, name == nil || isOnlyPart { continue }
            let typeName = type.type.string(in: type.bytes) + "/" + type.subtype.string(in: type.bytes)
            found.append(AttachmentInfo(
                number: part.number, name: name, type: typeName, encodedSize: part.size, isInline: disposition?.kind == .inline))
        }
        return found
    }

    /// The part's type and disposition as a header, so that file names get the same treatment
    /// everywhere: encodings, continuations and unsafe characters.
    private static func describe(_ part: BodyStructure.Part, _ response: Response) -> HeaderBlock? {
        var bytes = ByteBuffer()
        func isToken(_ view: ByteView) -> Bool {
            !view.isEmpty && response.bytes.withSpan(of: view) { span in
                span.indices.allSatisfy { index in
                    switch span[index] {
                    case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x21, 0x23...0x27, 0x2A, 0x2B, 0x2D, 0x2E, 0x5E...0x60, 0x7C, 0x7E: true
                    default: false
                    }
                }
            }
        }
        func add(_ parameters: [BodyStructure.Parameter]) {
            for parameter in parameters.prefix(MIMEParameters.limit) where isToken(parameter.name) {
                bytes.append(";")
                bytes.append(parameter.name, from: response.bytes)
                bytes.append("=")
                if isToken(parameter.value) {
                    bytes.append(parameter.value, from: response.bytes)
                    continue
                }
                bytes.append("\"")
                response.bytes.withSpan(of: parameter.value) { span in
                    for index in span.indices {
                        switch span[index] {
                        case 0, 0x0A, 0x0D: bytes.append(0x20)
                        case 0x22, 0x5C:
                            bytes.append(0x5C)
                            bytes.append(span[index])
                        default: bytes.append(span[index])
                        }
                    }
                }
                bytes.append("\"")
            }
        }
        bytes.append("Content-Type: ")
        if let type = part.type, isToken(type), isToken(part.subtype) {
            bytes.append(type, from: response.bytes)
            bytes.append("/")
            bytes.append(part.subtype, from: response.bytes)
        } else {
            bytes.append("application/octet-stream")
        }
        add(part.parameters)
        if let disposition = part.disposition, isToken(disposition) {
            bytes.append("\r\nContent-Disposition: ")
            bytes.append(disposition, from: response.bytes)
            add(part.dispositionParameters)
        }
        bytes.append("\r\n\r\n")
        return header(bytes)
    }
}

/// Keeps the highest UIDs of a search result, without expanding its ranges: a server may answer
/// `1:4294967295`.
private struct NewestUIDs {
    let limit: Int
    let before: UInt32
    /// Highest first.
    private(set) var uids: [UInt32] = []

    init(limit: Int, before: UInt32) {
        self.limit = limit
        self.before = before
    }

    mutating func add(_ ranges: some Sequence<ClosedRange<UInt32>>) {
        var found = Set(uids)
        for range in ranges {
            // `before` is a hint for the server. Holding it to that keeps pages from repeating.
            guard before == .max || range.lowerBound < before else { continue }
            var uid = before == .max ? range.upperBound : min(range.upperBound, before - 1)
            for _ in 0..<limit {
                found.insert(uid)
                if uid == range.lowerBound { break }
                uid -= 1
            }
            // Sorting now and then keeps the set small and the work in step with the input.
            if found.count > 50 * limit { found = Set(found.sorted(by: >).prefix(limit)) }
        }
        uids = Array(found.sorted(by: >).prefix(limit))
    }
}

/// Collects the body sections of each message, up to a limit for each section.
private struct SectionCollector {
    let limit: Int
    private var handedOn: [ByteBuffer?] = []

    init(limit: Int) { self.limit = limit }

    /// Returns a message once it is complete, with the bytes of its sections in the server's order, and
    /// `nil` for one that was missing or too long.
    mutating func add<T, C>(_ delivery: Client<T, C>.Delivery) -> (Response, FetchedMessage, [ByteBuffer?])? {
        switch delivery {
        case .sectionStart(let size):
            handedOn.append(size <= limit ? ByteBuffer(capacity: size) : nil)
        case .sectionPiece(let view, let buffer):
            handedOn[handedOn.count - 1]?.append(view, from: buffer)
        case .response(let response):
            guard case .fetch(let message) = response.content else { return nil }
            defer { handedOn = [] }
            var next = handedOn[...]
            let sections = message.sections.map { section -> ByteBuffer? in
                switch section.content {
                case .missing: return nil
                case .handedOn: return next.popFirst() ?? nil
                case .bytes(let view):
                    guard view.length <= limit else { return nil }
                    var copy = ByteBuffer(capacity: view.length)
                    copy.append(view, from: response.bytes)
                    return copy
                }
            }
            return (response, message, sections)
        }
        return nil
    }
}

/// Takes a message apart as it arrives. A class, because a ``MessageSummary`` can't be copied into a
/// closure.
private final class TextReader {
    private var parser = MIMEParser()
    private var summary: MessageSummary
    private(set) var header: HeaderBlock?
    private(set) var count = 0
    private var hasStarted = false

    init(preference: MessageSummary.Preference, limit: Int) { summary = MessageSummary(preferring: preference, textLimit: limit) }

    /// A second section would be mixed into the first.
    func start() throws {
        guard !hasStarted else { throw ReadingError.unreadable }
        hasStarted = true
    }

    func add(_ view: ByteView, from buffer: ByteBuffer) throws {
        count += view.length
        var taken = 0
        while taken < view.length {
            taken += buffer.withSpan(of: view.subview(taken..<view.length)) { parser.append($0) }
            try drain()
        }
    }

    func finish() throws {
        parser.finish()
        try drain()
    }

    private func drain() throws {
        do {
            while let event = try parser.next() {
                if header == nil, case .partStarted(let part) = event { header = part.header }
                summary.add(event, from: parser.buffer)
            }
        } catch { throw ReadingError.unreadable }
    }

    var issues: MIMEIssues { parser.issues }

    var pieces: [MessageText.Piece] {
        summary.texts.map {
            MessageText.Piece(
                text: $0.utf8.readableView.string(in: $0.utf8), isHTML: $0.isHTML, isTruncated: $0.isTruncated, isGuessed: $0.isGuessed)
        }
    }
}

/// IMAP's date and time, such as `17-Jul-1996 02:44:25 -0700`.
package enum InternalDate {
    /// Seconds since 1970, or `nil` if it isn't a date.
    package static func seconds(_ text: String) -> Int64? {
        // A day below 10 can have a space in front.
        let fields = text.split(separator: " ")
        guard fields.count == 3 else { return nil }
        let date = fields[0].split(separator: "-", omittingEmptySubsequences: false)
        let time = fields[1].split(separator: ":", omittingEmptySubsequences: false)
        let zone = fields[2]
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        func number(_ text: some StringProtocol, _ range: ClosedRange<Int64>, digits: ClosedRange<Int>) -> Int64? {
            guard digits.contains(text.utf8.count), text.utf8.allSatisfy(ResponseCursor.isDigit), let value = Int64(text) else { return nil }
            return range.contains(value) ? value : nil
        }
        guard date.count == 3, time.count == 3, zone.utf8.count == 5, let sign = zone.first, sign == "+" || sign == "-",
              let day = number(date[0], 1...31, digits: 1...2), let month = months.firstIndex(of: date[1].lowercased()),
              let year = number(date[2], 1900...9999, digits: 4...4), let hour = number(time[0], 0...23, digits: 2...2),
              let minute = number(time[1], 0...59, digits: 2...2), let second = number(time[2], 0...60, digits: 2...2),
              let zoneHour = number(zone.dropFirst().prefix(2), 0...23, digits: 2...2),
              let zoneMinute = number(zone.suffix(2), 0...59, digits: 2...2) else { return nil }
        // Days since 1970, counting years from March so that the leap day comes last.
        let monthFromMarch = (Int64(month) + 10) % 12
        let marchYear = monthFromMarch >= 10 ? year - 1 : year
        let days = marchYear * 365 + marchYear / 4 - marchYear / 100 + marchYear / 400 + (monthFromMarch * 153 + 2) / 5 + day - 1 - 719_468
        let offset = (zoneHour * 60 + zoneMinute) * 60 * (sign == "-" ? -1 : 1)
        return days * 86400 + hour * 3600 + minute * 60 + second - offset
    }
}
