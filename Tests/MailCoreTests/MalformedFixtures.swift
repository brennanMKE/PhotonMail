import MailCore
import Testing

/// A malformed message, written by hand. The people in it are invented.
struct MalformedFixture: Sendable, CustomTestStringConvertible {
    var name: String
    var bytes: [UInt8]
    /// What the undamaged fixture must give, which shows that it has the fault it is named for.
    var parts: Int
    var issues: MIMEIssues

    var testDescription: String { name }

    /// Every line of `text` ends in CRLF. `␍`, `␊` and `␀` stand for a CR, LF and NUL alone, and `¿`
    /// for the byte 0xFF.
    init(_ name: String, parts: Int = 1, issues: MIMEIssues = [], _ text: String) {
        self.name = name
        self.parts = parts
        self.issues = issues
        bytes = []
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\n": bytes += [0x0D, 0x0A]
            case "␍": bytes.append(0x0D)
            case "␊": bytes.append(0x0A)
            case "␀": bytes.append(0)
            case "¿": bytes.append(0xFF)
            default: bytes += Array(String(scalar).utf8)
            }
        }
    }

    static let all: [MalformedFixture] = headers + addresses + encodings + parameters + bodies + structure

    // MARK: Headers (#0016)

    private static let headers: [MalformedFixture] = [
        .init("header lines", issues: .malformedHeader, """
             leading continuation
            From: Ana Ruiz <ana@example.com>
            no colon here
             continued
            Subject : space before the colon
            : no name
            Näme: 8-bit name
            Subject: folded
            \t and
              again
            To: ben@example.org

            Text
            """),
        .init("unusual bytes in a header", issues: .malformedHeader, """
            From: Ana <ana@example.com>␊Bcc: eve@example.net
            Subject: one␍two␀three
            X-Raw: ¿¿ caf¿

            Text␊with␍bare␀bytes
            """),
        .init("header without an end", """
            From: ana@example.com
            Subject: nothing follows
            Message-ID: <a1@example.com
            """),
        .init("lines that end in LF only", issues: .malformedHeader, "From: ana@example.com␊To: ben@example.org␊␊Text␊"),
        .init("threads", """
            Message-ID: <r9@example.com>
            In-Reply-To: <r1@example.com> <r2@example.com>
            References: <r1@example.com><r2@example.com> junk <r3 @example.com>
             <r4@@example.com> <"r5"@example.com> <r6@[IPv6:2001:db8::1]> <>

            Text
            """),
    ]

    // MARK: Addresses (#0017)

    private static let addresses: [MalformedFixture] = [
        .init("addresses that pose as others", """
            From: ana@example.com <eve@example.net>
            Sender: "ana@example.com" <eve@example.net>
            Reply-To: =?utf-8?q?ana=40example=2Ecom?= <eve@example.net>
            To: "a@example.com"@example.net, ben@example.org@example.net, Ruiz, Ana <ana@example.com>
            Cc: ana@example.com(<eve@example.net>), ana (comment \\) (nested) @ example . com

            Text
            """),
        .init("addresses that do not end", """
            From: "Ana <ana@example.com>
            To: Friends: ana@example.com, Ben <ben@example.org>, (never closed ((( <x@example.com>
            Cc: <@relay.example,@other.example:ana@example.com>, <ana@example.com, <<ben@example.org>>
            Bcc: ana@[192.0.2.1, ana@[IPv6:2001:db8::1], Team:;, undisclosed:, ;;, @, <>
            Reply-To: ¿na@example.com, ána@exämple.com, a..b@example.com, .a@example.com

            Text
            """),
    ]

    // MARK: Encoded words and character sets (#0018)

    private static let encodings: [MalformedFixture] = [
        .init("encoded words", """
            Subject: =?utf-8?Q?caf=C3?= =?utf-8?Q?=A9?= =?utf-8?B?4oI=?= =?utf-8?B?rA==?=
            X-Broken: =?utf-8?Q?a=?= =?utf-8?Q?=4?= =?utf-8?B?A?= =?utf-8?B?!?= =??Q?a?= =?utf-8?X?a?= =?utf-8?Q?a
            X-Breaks: =?utf-8?Q?a=0D=0ABcc:_eve@example.net=00?= =?utf-7?Q?+AA0ACg-?=
            X-Sets: =?x-odd?Q?caf=E9?= =?koi8-r?B?8NLJ18XU?= =?iso-2022-jp?B?GyRCJDMbKEI=?= =?utf-16?B?/v8A?= =?char?Q?a?=
            From: =?utf-8*en?Q?Ana?= <ana@example.com>, "=?utf-8?Q?Ben?=" <ben@example.org>

            Text
            """),
        .init("text that is not in its character set", parts: 5, """
            Content-Type: multipart/mixed; boundary=b

            --b
            Content-Type: text/plain; charset=utf-8

            caf¿ é
            --b
            Content-Type: text/plain; charset=iso-2022-jp

            \u{1B}$B$3$s$\u{1B}(B ok \u{1B}$ \u{1B}$B$
            --b
            Content-Type: text/plain; charset=utf-7

            +AGEAYg- +2AA- +A +
            --b
            Content-Type: text/plain; charset="x-unknown/../char"

            é¿
            --b--
            """),
    ]

    // MARK: Parameters and names (#0019)

    private static let parameters: [MalformedFixture] = [
        .init("parameters", issues: .doubtfulHeader, """
            Content-Type: text/plain; charset=utf-8; charset=koi8-r; ; =x; name; format="flowed
            Content-Disposition: attachment; filename*1=b; filename*0="a"; filename*01=c; filename*3*=%41%4;
             filename*=utf-8'en'%e2%82%ac%zz; filename="../../etc/passwd"
            Content-Transfer-Encoding: 8bit; x=y
            Content-Type: text/html

            Text
            """),
        .init("names that are paths", parts: 6, issues: [.doubtfulHeader, .unknownEncoding], """
            Content-Type: multipart/mixed; boundary="b"

            --b
            Content-Disposition: attachment; filename="..\\\\..\\\\C:\\\\evil.exe"

            1
            --b
            Content-Disposition: attachment; filename*=utf-8''..%2F..%2Fevil%00%0D%0A%E2%80%AEfdp.exe

            2
            --b
            Content-Disposition: attachment; filename="=?utf-8?B?Li4vLi4vTlVM?="

            3
            --b
            Content-Type: application/pdf; name=my file.pdf

            4
            --b
            Content-Disposition: filename=....
            Content-Transfer-Encoding: x-uuencode

            5
            --b--
            """),
        .init("types", parts: 5, issues: .doubtfulHeader, """
            Content-Type: multipart/digest; boundary=b

            --b
            Content-Type: text

            From: ana@example.com

            Text
            --b
            Content-Type: / (never closed

            Subject: Hi
            --b--
            """),
    ]

    // MARK: Transfer encodings (#0020)

    private static let bodies: [MalformedFixture] = [
        .init("damaged base64", parts: 5, """
            Content-Type: multipart/mixed; boundary=b

            --b
            Content-Transfer-Encoding: base64

            SGVs!bG8*
            --b
            Content-Transfer-Encoding: base64

            SGVsbG8=IHdvcmxk
            --b
            Content-Transfer-Encoding: base64

            =
            --b
            Content-Type: text/html
            Content-Transfer-Encoding: BASE64

            S G V
            sbG8gQ
            --b--
            """),
        .init("damaged quoted-printable", """
            Content-Type: text/plain; charset=iso-8859-1
            Content-Transfer-Encoding: quoted-printable

            caf=E9 =e9 =E =XY = x =\u{20}
            soft=\u{20}\u{20}
            break trailing   \t
            long\(String(repeating: " ", count: 200))gap
            é == =␊bare␍ =␍ last=
            """),
    ]

    // MARK: Structure (#0021)

    private static let structure: [MalformedFixture] = [
        .init("no final boundary", parts: 4, issues: .missingEnd, """
            Content-Type: multipart/mixed; boundary=outer

            --outer
            Content-Type: multipart/alternative; boundary=inner

            --inner

            Plain
            --inner
            Content-Type: text/html

            <p>HTML
            """),
        .init("boundaries that start alike", parts: 4, issues: [
            .malformedHeader, .hiddenBoundary, .doubtfulBoundary, .boundaryAfterEnd, .noParts, .textBeforeParts, .textAfterParts,
        ], """
            Content-Type: multipart/mixed; boundary=a

            Before
            --a
            Content-Type: multipart/mixed; boundary=a--

            --a----
            --a
            Content-Type: multipart/mixed; boundary="ab"

            --ab\u{20}\t
            X: 1␊--a

            One␊--a␊
            --abc
            --ab-
            --ab--
            --a--
            --a

            After
            """),
        .init("boundary in a header", parts: 3, """
            Content-Type: multipart/mixed; boundary=b

            --b
            Content-Type: text/plain;
            --b
            Subject: again
            --b--
            """),
        .init("boundaries that cannot be used", parts: 4, issues: [.unusableBoundary, .doubtfulBoundary, .doubtfulHeader], """
            Content-Type: multipart/mixed; boundary*0=b; boundary*1*=%20c

            --b c
            Content-Type: multipart/mixed

            --
            --b c
            Content-Type: multipart/mixed; boundary=""

            ----
            --b c
            Content-Type: multipart/mixed; boundary*=''b%0D%0A--c

            --b
            --c
            --b c--
            """),
        .init("containers with an encoding", parts: 5, issues: [.encodedContainer, .unknownEncoding, .doubtfulHeader], """
            Content-Type: multipart/mixed; boundary=b
            Content-Transfer-Encoding: base64

            --b
            Content-Type: message/rfc822
            Content-Transfer-Encoding: base64

            U3ViamVjdDogSGkNCg0KVGV4dA==
            --b
            Content-Type: multipart/mixed; boundary=c
            Content-Transfer-Encoding: x-odd

            --c

            Not opened
            --c--
            --b
            Content-Type: message/rfc822

            Subject: Attached

            Text
            --b--
            """),
        .init("deep nesting", parts: 7, issues: .tooDeep,
              (0..<7).map { "Content-Type: multipart/mixed; boundary=b\($0)\n\n--b\($0)\n" }.joined() + "\nText\n"
                + (0..<7).reversed().map { "--b\($0)--\n" }.joined()),
        .init("versions", parts: 7, """
            Content-Type: multipart/alternative; boundary=b

            --b

            \u{20}
            --b
            Content-Type: multipart/related; boundary=c

            --c
            Content-Type: text/html; charset=windows-1252

            <img src="cid:1"> ¿
            --c
            Content-Type: image/png; name="1.png"
            Content-Disposition: inline
            Content-ID: <1>

            \u{89}PNG
            --c--
            --b
            Content-Type: text/html

            <b>
            --b
            Content-Type: text/calendar

            BEGIN:VCALENDAR
            --b--
            """),
    ]
}

/// Damages a message at random. The same generator gives the same damage.
enum Damage {
    /// Longest damaged message, so that every round stays short.
    static let maximumSize = 16 * 1024

    private static let fragments: [[UInt8]] = [
        "\r\n", "\r", "\n", "\0", "--", "\r\n--b\r\n", "\r\n--b--\r\n", "\r\n\r\n", "=?", "?=", "=?utf-8?B?", "\"", "\\", "(", ")", "<", ">",
        "@", ",", ";", ":", "*0*=", "%", "''", "=", " ", "\t", "\r\n ", "Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\n",
        "Content-Type: message/rfc822\r\n\r\n",
    ].map { Array($0.utf8) }

    static func apply(to input: [UInt8], using random: inout SeededGenerator) -> [UInt8] {
        var bytes = input
        for _ in 0..<Int.random(in: 1...6, using: &random) {
            guard !bytes.isEmpty else { break }
            let place = Int.random(in: 0..<bytes.count, using: &random)
            let range = place..<min(place + Int.random(in: 1...40, using: &random), bytes.count)
            switch Int.random(in: 0..<7, using: &random) {
            case 0: bytes[place] ^= 1 << UInt8.random(in: 0..<8, using: &random)
            case 1: bytes[place] = .random(in: 0...255, using: &random)
            case 2: bytes.removeSubrange(range)
            case 3:
                // Usually a few times, sometimes enough to reach a limit.
                let count = Int.random(in: 0..<8, using: &random) == 0 ? 300 : 3
                bytes.insert(contentsOf: Array(repeating: bytes[range], count: count).joined(), at: place)
            case 4: bytes.insert(contentsOf: fragments.randomElement(using: &random)!, at: place)
            case 5: bytes.insert(contentsOf: Array(bytes[range]), at: Int.random(in: 0...bytes.count, using: &random))
            default:
                // Cuts are rarer, because they hide the rest.
                if Bool.random(using: &random) { bytes.removeSubrange(place...) } else { bytes.removeSubrange(..<place) }
            }
        }
        return Array(bytes.prefix(maximumSize))
    }

    /// Cuts `input` into pieces of random sizes.
    static func pieces(of input: [UInt8], using random: inout SeededGenerator) -> [ArraySlice<UInt8>] {
        let largest = [1, 7, 100, 3000].randomElement(using: &random)!
        var pieces: [ArraySlice<UInt8>] = []
        var start = 0
        while start < input.count {
            let end = min(start + Int.random(in: 1...largest, using: &random), input.count)
            pieces.append(input[start..<end])
            start = end
        }
        return pieces
    }
}
