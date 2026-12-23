// Copied from PhotonHTTP 0.1.1, Sources/sws-bench/AllocationCounter.swift, and shortened. Its licence:
//
// MIT License
//
// Copyright (c) 2026 Brennan Stehling
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

#if canImport(Darwin)
import Darwin
import Synchronization

/// Counts heap allocations of the whole process, on macOS only.
///
/// libmalloc calls the function that its variable `malloc_logger` points to on every allocation and
/// free. This is the hook that `MallocStackLogging` uses.
enum AllocationCounter {
    typealias Logger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

    nonisolated(unsafe) private static let slot: UnsafeMutablePointer<Logger?>? = {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        return dlsym(rtldDefault, "malloc_logger")?.assumingMemoryBound(to: Logger?.self)
    }()

    /// Allocations while `body` runs, or `nil` if they can't be counted.
    static func count(_ body: () async throws -> Void) async rethrows -> Int? {
        guard let slot, slot.pointee == nil else {
            try await body()
            return nil
        }
        let start = allocations.load(ordering: .relaxed)
        slot.pointee = logger
        defer { slot.pointee = nil }
        try await body()
        return allocations.load(ordering: .relaxed) - start
    }
}

private let allocations = Atomic<Int>(0)

private let logger: AllocationCounter.Logger = { type, _, _, _, _, _ in
    if type & 0x2 != 0 { allocations.add(1, ordering: .relaxed) }   // MALLOC_LOG_TYPE_ALLOCATE
}
#else
enum AllocationCounter {
    static func count(_ body: () async throws -> Void) async rethrows -> Int? {
        try await body()
        return nil
    }
}
#endif
