/// Keeps the optimizer from removing a result that nobody uses.
@inline(never)
@_optimize(none)
func blackHole<T>(_ value: T) {}

extension Duration {
    var nanoseconds: Double { self / .nanoseconds(1) }
}

/// A number with `digits` decimals. Foundation's formatting isn't needed for this alone.
func decimal(_ value: Double, _ digits: Int = 1) -> String {
    var scale = 1.0
    for _ in 0..<digits { scale *= 10 }
    let rounded = Int((value * scale).rounded())
    guard digits > 0 else { return "\(rounded)" }
    let fraction = String(rounded % Int(scale))
    return "\(rounded / Int(scale)).\(String(repeating: "0", count: digits - fraction.count))\(fraction)"
}

func percentile(_ sorted: [Double], _ percent: Int) -> Double { sorted[(sorted.count - 1) * percent / 100] }

/// Prints one row of a Markdown table: time and allocations for each call of `operation`.
///
/// - Parameter bytes: What one call reads, to give the speed as well.
func measure(_ name: String, bytes: Int = 0, _ operation: () async throws -> Void) async rethrows {
    let clock = ContinuousClock()
    // Long enough that reading the clock doesn't matter.
    var batch = 1
    while true {
        let start = clock.now
        for _ in 0..<batch { try await operation() }
        if clock.now - start > .milliseconds(1) { break }
        batch *= 2
    }
    var samples: [Double] = []
    for _ in 0..<200 {
        let start = clock.now
        for _ in 0..<batch { try await operation() }
        samples.append((clock.now - start).nanoseconds / Double(batch))
    }
    samples.sort()
    let allocations = try await AllocationCounter.count { for _ in 0..<batch { try await operation() } }
    let median = percentile(samples, 50)
    let speed = bytes > 0 ? decimal(Double(bytes) / median, 2) + " GB/s" : "–"
    let perCall = allocations.map { decimal(Double($0) / Double(batch), 2) } ?? "–"
    print("| \(name) | \(decimal(median)) | \(decimal(percentile(samples, 99))) | \(speed) | \(perCall) |")
}

func printMeasureHeader() {
    print("| Operation | Median ns | p99 ns | Speed | Allocations |\n|---|---:|---:|---:|---:|")
}
