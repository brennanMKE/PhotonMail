import HTTPCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Reads a password from standard input: from a terminal without showing it, or else everything up to the end.
enum PasswordInput {
    enum Problem: Error, Equatable, CustomStringConvertible {
        case nothing
        case tooLong
        case severalLines
        case notText
        case different
        case terminal(code: Int32)
        case signals(code: Int32)
        /// It asked to stop.
        case signal(Int32)

        var description: String {
            switch self {
            case .nothing: "there was no password"
            case .tooLong: "the password is longer than \(limit) bytes"
            case .severalLines: "the password must be a single line"
            case .notText: "the password must be text in UTF-8"
            case .different: "the two passwords aren't the same"
            case .terminal(let code): "the terminal can't hide what is typed: \(String(cString: strerror(code)))"
            case .signals(let code): "can't wait for signals: \(String(cString: strerror(code)))"
            case .signal: "stopped"
            }
        }
    }

    /// In bytes. The same as what a login can have.
    static let limit = 1000

    /// - Parameters:
    ///   - input: normally standard input.
    ///   - say: shows a text without a line end, on the terminal.
    static func read(from input: Int32, say: @escaping @Sendable (String) -> Void) async throws(Problem) -> String {
        // A thread of its own, because this may wait for a person.
        let pool = BlockingPool(threads: 1)
        guard isatty(input) == 1 else {
            return try await blocking(on: pool) { () throws(Problem) in
                var bytes = try line(from: input, isTerminal: false)
                if bytes.last == 0x0A { bytes.removeLast() }
                if bytes.last == 0x0D { bytes.removeLast() }
                return try text(bytes)
            }
        }
        return try await hidden(input, on: pool, say: say)
    }

    private static func hidden(_ input: Int32, on pool: BlockingPool, say: @escaping @Sendable (String) -> Void) async throws(Problem) -> String {
        // First the signals, so that none can end the program while the terminal is quiet.
        let signals: StopSignals
        do { signals = try StopSignals([SIGINT, SIGTERM, SIGHUP, SIGQUIT]) } catch { throw .signals(code: error.code) }
        // Ctrl-Z would leave the shell with a quiet terminal.
        let stopHandler = signal(SIGTSTP, SIG_IGN)
        defer { signal(SIGTSTP, stopHandler) }

        let terminal: QuietTerminal
        do { terminal = try QuietTerminal(input) } catch {
            signals.stop()
            _ = await signals.wait()
            throw error
        }
        enum Event: Sendable {
            case password(Result<String, Problem>)
            case signal(Int32?)
        }
        let result: Result<String, Problem> = await withTaskGroup(of: Event.self) { group in
            // Whatever comes first turns the echo on again. For a signal, that is before the old handlers are back.
            group.addTask { .signal(await signals.wait { terminal.restore() }) }
            group.addTask {
                do throws(Problem) {
                    let password = try await blocking(on: pool) { () throws(Problem) in
                        defer { terminal.restore() }
                        say("Password, which isn't shown: ")
                        let first = try text(try typed(input, say))
                        say("The same again: ")
                        guard try typed(input, say) == Array(first.utf8) else { throw .different }
                        return first
                    }
                    return .password(.success(password))
                } catch {
                    return .password(.failure(error))
                }
            }
            var result = Result<String, Problem>.failure(.nothing)
            while let event = await group.next() {
                switch event {
                case .password(let password):
                    result = password
                    signals.stop()
                case .signal(let number?):
                    say("\n")
                    // The other task waits for the terminal, so this program can only end as the signal wants it.
                    kill(getpid(), number)
                    // It is delivered to another thread, a moment later.
                    try? await Task.sleep(for: .seconds(2))
                    exit(128 + number)
                case .signal(nil): break
                }
            }
            return result
        }
        return try result.get()
    }

    /// One line, without its end.
    private static func typed(_ input: Int32, _ say: @Sendable (String) -> Void) throws(Problem) -> [UInt8] {
        // The person's own line end wasn't shown either.
        defer { say("\n") }
        var bytes = try line(from: input, isTerminal: true)
        if bytes.last == 0x0A { bytes.removeLast() }
        return bytes
    }

    /// Up to and with a line end from a terminal, and otherwise everything.
    private static func line(from input: Int32, isTerminal: Bool) throws(Problem) -> [UInt8] {
        var bytes: [UInt8] = []
        var piece = [UInt8](repeating: 0, count: limit + 3)
        while !(isTerminal && bytes.last == 0x0A) {
            let count = systemRead(input, &piece, piece.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw .nothing }
            if count == 0 { break }
            bytes += piece.prefix(count)
            // Room for a line end of two bytes.
            guard bytes.count <= limit + 2 else { throw .tooLong }
        }
        return bytes
    }

    private static func text(_ bytes: [UInt8]) throws(Problem) -> String {
        guard !bytes.isEmpty else { throw .nothing }
        guard bytes.count <= limit else { throw .tooLong }
        guard !bytes.contains(0x0A), !bytes.contains(0x0D) else { throw .severalLines }
        guard let text = String(validating: bytes, as: UTF8.self), !bytes.contains(0) else { throw .notText }
        return text
    }
}

/// A terminal that doesn't show what is typed, until ``restore()``.
private struct QuietTerminal: Sendable {
    private let file: Int32
    private let before: tcflag_t

    init(_ file: Int32) throws(PasswordInput.Problem) {
        self.file = file
        var settings = termios()
        guard tcgetattr(file, &settings) == 0 else { throw .terminal(code: errno) }
        before = settings.c_lflag
        settings.c_lflag &= ~tcflag_t(ECHO | ECHOE | ECHOK | ECHONL)
        // What was typed before the question is thrown away.
        let result = tcsetattr(file, TCSAFLUSH, &settings)
        let code = errno
        // The call also succeeds if it changed only a part.
        guard result == 0, tcgetattr(file, &settings) == 0, settings.c_lflag & tcflag_t(ECHO | ECHONL) == 0 else {
            restore()
            throw .terminal(code: result == 0 ? ENOTTY : code)
        }
    }

    /// As it was. What was typed and not read is thrown away, so that no shell runs the rest of a password. It may
    /// be called more than once.
    func restore() {
        var settings = termios()
        guard tcgetattr(file, &settings) == 0 else { return }
        settings.c_lflag = before
        // Not `TCSAFLUSH`, which would wait if the output is held up.
        tcflush(file, TCIFLUSH)
        while tcsetattr(file, TCSANOW, &settings) != 0, errno == EINTR {}
    }
}

private func systemRead(_ file: Int32, _ bytes: UnsafeMutableRawPointer, _ count: Int) -> Int { read(file, bytes, count) }
