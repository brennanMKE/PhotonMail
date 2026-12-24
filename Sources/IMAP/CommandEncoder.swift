package import HTTPCore

/// Writes commands as bytes, in the way this server understands.
package struct CommandEncoder: Sendable, Equatable {
    /// The server takes short literals without being asked first (`LITERAL-` or `LITERAL+`, RFC 7888).
    package var hasShortLiterals = false
    /// The server takes the first SASL answer with the command (`SASL-IR`, RFC 4959).
    package var hasInitialResponse = false
    /// The server gives search results as ranges (`ESEARCH`, RFC 4731).
    package var hasExtendedSearch = false
    /// `UTF8=ACCEPT` is enabled, so strings are UTF-8.
    package var isUTF8 = false

    package init() {}

    /// A command to send in one or more pieces.
    ///
    /// Send a piece, wait for the server's `+`, and send the next. If a tagged reply comes instead,
    /// the server refused the command and the rest must not be sent.
    ///
    /// It can hold a password, so printing it shows nothing.
    package struct Encoded: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        package fileprivate(set) var pieces: [ByteBuffer] = [ByteBuffer()]

        package var description: String { "Encoded(\(pieces.count) pieces)" }
        package var debugDescription: String { description }
        package var customMirror: Mirror { Mirror(self, children: [:]) }

        fileprivate mutating func add(_ text: some Sequence<UInt8>) { pieces[pieces.count - 1].append(contentsOf: text) }
        fileprivate mutating func add(_ text: String) { add(text.utf8) }
    }

    /// The tag of the command with this number.
    package static func tag(_ number: UInt32) -> String { "A\(number)" }

    package func encode(_ command: Command, number: UInt32) -> Encoded {
        var output = Encoded()
        output.add(Self.tag(number) + " ")
        switch command {
        case .capability: output.add("CAPABILITY")
        case .idle:
            // The second piece ends it.
            output.add("IDLE\r\n")
            output.pieces.append(ByteBuffer())
            output.add("DONE")
        case .noop: output.add("NOOP")
        case .logout: output.add("LOGOUT")
        case .unselect: output.add("UNSELECT")
        case .enableUTF8: output.add("ENABLE UTF8=ACCEPT")
        case .list: output.add(#"LIST "" "*""#)
        case .login(let credentials):
            output.add("LOGIN ")
            add(Array(credentials.user.utf8), to: &output)
            output.add(" ")
            add(Array(credentials.password.utf8), to: &output)
        case .authenticate(let credentials):
            output.add("AUTHENTICATE PLAIN")
            if hasInitialResponse {
                output.add(" ")
            } else {
                output.add("\r\n")
                output.pieces.append(ByteBuffer())
            }
            output.add(credentials.plainResponse)
        case .status(let folder):
            output.add("STATUS ")
            add(folder.bytes, to: &output)
            output.add(" (MESSAGES UIDNEXT UIDVALIDITY UNSEEN)")
        case .examine(let folder):
            output.add("EXAMINE ")
            add(folder.bytes, to: &output)
        case .search(let query):
            output.add("UID SEARCH")
            if hasExtendedSearch { output.add(" RETURN (COUNT ALL)") }
            // Not allowed once UTF-8 is enabled (RFC 6855 section 3).
            if query.needsUTF8, !isUTF8 { output.add(" CHARSET UTF-8") }
            if let positions = query.positions { output.add(" \(positions.first):\(positions.last.map { String($0) } ?? "*")") }
            if query.keys.isEmpty { output.add(" ALL") }
            for key in query.keys {
                output.add(" ")
                add(key, to: &output)
            }
        case .fetch(let uids, let items, _):
            output.add("UID FETCH \(Self.text(uids)) (UID")
            for item in items { output.add(" " + Self.text(item)) }
            output.add(")")
        }
        output.add("\r\n")
        return output
    }

    func encode(_ command: ChangeCommand, number: UInt32) -> Encoded {
        var output = Encoded()
        output.add(Self.tag(number) + " ")
        switch command {
        case .select(let folder):
            output.add("SELECT ")
            add(folder.bytes, to: &output)
        case .look(let message):
            output.add("UID FETCH \(message.uid) (UID FLAGS)")
        case .setFlag(let flag, let isSet, let message):
            // Not `.SILENT`: the server then answers with the message's flags, which proves the change.
            output.add("UID STORE \(message.uid) \(isSet ? "+" : "-")FLAGS (\(flag.text))")
        case .move(let message, let folder):
            output.add("UID MOVE \(message.uid) ")
            add(folder.bytes, to: &output)
        case .addDraft(let folder, let size):
            output.add("APPEND ")
            add(folder.bytes, to: &output)
            // Never the short kind of literal, so that a server that refuses the draft doesn't get it.
            output.add(#" (\Draft \Seen) {\#(size)}"#)
        }
        output.add("\r\n")
        return output
    }

    // MARK: Parts of commands

    /// Adds a string, quoted if it can be and as a literal if not.
    private func add(_ bytes: [UInt8], to output: inout Encoded) {
        // RFC 9051 section 4.3: a line is best kept below 8,192 bytes, but old servers take less.
        if bytes.count <= Self.quotedLimit, bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F || $0 >= 0x80 && isUTF8 }) {
            output.add([0x22] + bytes.flatMap { $0 == 0x22 || $0 == 0x5C ? [0x5C, $0] : [$0] } + [0x22])
        } else if hasShortLiterals, bytes.count <= 4096 {
            output.add("{\(bytes.count)+}\r\n")
            output.add(bytes)
        } else {
            output.add("{\(bytes.count)}\r\n")
            output.pieces.append(ByteBuffer())
            output.add(bytes)
        }
    }

    private static let quotedLimit = 512

    private func add(_ key: SearchQuery.Key, to output: inout Encoded) {
        func add(_ name: String, _ text: String) {
            output.add(name + " ")
            self.add(Array(text.utf8), to: &output)
        }
        switch key {
        case .from(let text): add("FROM", text)
        case .to(let text): add("TO", text)
        case .cc(let text): add("CC", text)
        case .bcc(let text): add("BCC", text)
        case .subject(let text): add("SUBJECT", text)
        case .body(let text): add("BODY", text)
        case .text(let text): add("TEXT", text)
        case .header(let name, let text): add("HEADER \(name)", text)
        case .since(let day): output.add("SINCE \(day.text)")
        case .before(let day): output.add("BEFORE \(day.text)")
        case .seen: output.add("SEEN")
        case .unseen: output.add("UNSEEN")
        case .answered: output.add("ANSWERED")
        case .unanswered: output.add("UNANSWERED")
        case .flagged: output.add("FLAGGED")
        case .unflagged: output.add("UNFLAGGED")
        case .draft: output.add("DRAFT")
        case .notDraft: output.add("UNDRAFT")
        case .larger(let size): output.add("LARGER \(size)")
        case .smaller(let size): output.add("SMALLER \(size)")
        case .uids(let uids): output.add("UID \(Self.text(uids))")
        case .not(let key):
            output.add("NOT ")
            self.add(key, to: &output)
        case .or(let first, let second):
            output.add("OR ")
            self.add(first, to: &output)
            output.add(" ")
            self.add(second, to: &output)
        case .and(let keys):
            for (index, key) in keys.enumerated() {
                output.add(index == 0 ? "(" : " ")
                self.add(key, to: &output)
            }
            output.add(")")
        }
    }

    private static func text(_ uids: UIDSet) -> String {
        uids.ranges.map { $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound):\($0.upperBound)" }.joined(separator: ",")
    }

    private static func text(_ item: FetchItem) -> String {
        switch item {
        case .flags: "FLAGS"
        case .internalDate: "INTERNALDATE"
        case .size: "RFC822.SIZE"
        case .envelope: "ENVELOPE"
        case .structure: "BODYSTRUCTURE"
        case .section(let name, let range):
            // A count of 0 isn't allowed.
            "BODY.PEEK[\(name.text)]" + (range.map { "<\($0.lowerBound).\(max(1, $0.count))>" } ?? "")
        }
    }
}
