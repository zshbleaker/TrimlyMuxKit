import Testing

/// Expects two buffers to hold the same elements. Use it instead of `#expect(a == b)`:
/// for two collections that differ the testing library works out the difference, which
/// for a buffer of samples takes longer than the time limit of a CI job (Swift 6.3).
func expectSame<Buffer: Collection & Equatable>(
    _ actual: Buffer, _ expected: Buffer, _ label: String = "", sourceLocation: SourceLocation = #_sourceLocation
) where Buffer.Element: Equatable {
    let same = actual == expected
    guard !same else { return }
    let first = zip(actual, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset
    let start = label.isEmpty ? "" : "\(label): "
    let difference = first.map { "the first difference at \($0)" } ?? "one is the start of the other"
    let message = "\(start)\(actual.count) elements, expected \(expected.count), \(difference)"
    Issue.record(Comment(rawValue: message), sourceLocation: sourceLocation)
}
