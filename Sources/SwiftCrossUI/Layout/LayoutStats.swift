/// Fork diagnostics: layout work counters (not thread-safe; main actor only).
public enum LayoutStats {
    nonisolated(unsafe) public static var computed = 0
    nonisolated(unsafe) public static var cacheHits = 0
    nonisolated(unsafe) public static var commits = 0
    nonisolated(unsafe) public static var textMeasurements = 0
    nonisolated(unsafe) public static var computedByType: [String: Int] = [:]
    /// View graph nodes alive now: a count that keeps growing over repeated navigation is a leak.
    nonisolated(unsafe) public static var liveNodes = 0
    nonisolated(unsafe) public static var byTypeEnabled = false
    nonisolated(unsafe) public static var traceType: Any.Type?
    /// The views whose own inputs changed (a state, an observed property), by type: where each
    /// update starts. Counted while `byTypeEnabled`.
    nonisolated(unsafe) public static var invalidatedByType: [String: Int] = [:]
    /// Body evaluations under observation tracking, by type (counted while `byTypeEnabled`).
    nonisolated(unsafe) public static var trackedByType: [String: Int] = [:]

    static func recordInvalidation(_ type: Any.Type, cause: String) {
        guard byTypeEnabled else { return }
        let name = String(String(describing: type).prefix(160))
        invalidatedByType["\(cause):\(name)", default: 0] += 1
    }

    public static var summary: String {
        let top = computedByType.sorted { $0.value > $1.value }.prefix(200)
            .map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        let roots = invalidatedByType.sorted { $0.value > $1.value }.prefix(12)
            .map { "\($0.key)=\($0.value)" }.joined(separator: " | ")
        let tracked = trackedByType.sorted { $0.value > $1.value }.prefix(15)
            .map { "\($0.key)=\($0.value)" }.joined(separator: " | ")
        return "tracked[\(tracked)] nodes=\(liveNodes) computed=\(computed) cacheHits=\(cacheHits) commits=\(commits) text=\(textMeasurements) invalidated[\(roots)] \(top)"
    }

    public static func reset() {
        computed = 0; cacheHits = 0; commits = 0; textMeasurements = 0; computedByType = [:]; invalidatedByType = [:]; trackedByType = [:]
    }
}
