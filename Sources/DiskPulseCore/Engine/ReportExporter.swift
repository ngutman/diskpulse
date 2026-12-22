import Foundation

public enum ReportFormat: String, CaseIterable, Sendable {
    case markdown, json
}

public enum ReportExporter {
    // Both formats use this allowlist. Raw models also contain path IDs, process and Git
    // details, mount points, snapshot names and permission errors that can leak identities.
    private struct Report: Encodable {
        struct Row: Encodable {
            let name: String
            let path: String
            let purpose: PurposeCategory
            let software: String
            let volume: String
            let allocatedBytes: Int64
            let logicalBytes: Int64
            let deltaBytes: Int64
            let cleanup: CleanupTier
            let flags: APFSFlags
        }
        let timestamp: Date
        let window: TimeWindow
        let capacityCeilingBytes: Int64
        let capacityInUseBytes: Int64
        let strictFreeBytes: Int64
        let availableImportantBytes: Int64
        let coverage: CoverageReport
        let items: [Row]
        let netChangeBytes: Int64
        let redacted: Bool

        init(_ container: APFSContainerSnapshot, _ items: [ClassifiedItem], _ deltas: [DeltaEntry],
             _ coverage: CoverageReport, _ window: TimeWindow, _ redact: Bool) {
            self.window = window
            timestamp = container.timestamp
            capacityCeilingBytes = container.capacityCeilingBytes
            capacityInUseBytes = container.capacityInUseBytes
            strictFreeBytes = container.strictFreeBytes
            availableImportantBytes = container.availableImportantBytes
            redacted = redact
            self.coverage = redact ? CoverageReport(
                hasFullDiskAccess: coverage.hasFullDiskAccess, attributedFraction: coverage.attributedFraction,
                unattributedBytes: coverage.unattributedBytes, permissionLimitedPaths: coverage.permissionLimitedPaths.map {
                    PermissionLimitedEntry(path: "[redacted]", errnoCode: $0.errnoCode, isLikelyFDAFixable: $0.isLikelyFDAFixable)
                }, localSnapshotCount: coverage.localSnapshotCount, datalessPlaceholderCount: coverage.datalessPlaceholderCount,
                hardLinkSavedBytes: coverage.hardLinkSavedBytes, lastReconciledAt: coverage.lastReconciledAt) : coverage
            let changes = Dictionary(deltas.filter { $0.window == window }.map { ($0.id, $0.deltaBytes) }, uniquingKeysWith: +)
            netChangeBytes = changes.values.reduce(0, +)
            var included = Set(items.map(\.id))
            let absent = deltas.filter { $0.window == window && included.insert($0.id).inserted }.map(\.item)
            self.items = (items + absent).enumerated().map { index, item in
                Row(name: redact ? "Item \(index + 1)" : item.name, path: redact ? "[redacted]" : item.path,
                    purpose: item.purpose, software: redact ? "[redacted]" : item.software,
                    volume: redact ? "[redacted]" : item.volume, allocatedBytes: item.allocatedBytes,
                    logicalBytes: item.logicalBytes, deltaBytes: changes[item.id] ?? 0, cleanup: item.cleanup, flags: item.flags)
            }
        }

        var markdown: String {
            func cell(_ text: String) -> String {
                text.components(separatedBy: .newlines).joined(separator: " ")
                    .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "|", with: "\\|")
                    .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                    .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
            }
            let size = ByteFormatting.decimalString
            let signed = ByteFormatting.signedDeltaString
            var lines = [
                "# DiskPulse storage report", "",
                "\(timestamp.ISO8601Format()) · \(window.longLabel) · \(redacted ? "Paths redacted" : "Full paths")", "",
                "Used \(size(capacityInUseBytes)) of \(size(capacityCeilingBytes)) · Strict free \(size(strictFreeBytes)) · Available including purgeable \(size(availableImportantBytes))",
                "Net change \(signed(netChangeBytes)) · Unattributed \(size(coverage.unattributedBytes))",
                "Permission-limited paths \(coverage.permissionLimitedPaths.count) · Local snapshots \(coverage.localSnapshotCount) · Cloud placeholders \(coverage.datalessPlaceholderCount)", "",
                "Allocated bytes measure current usage. Shared blocks and snapshots can reduce recoverable space.", "",
                "| Item | Path | Purpose | Software | Volume | Allocated | Logical | Change | Cleanup |",
                "| --- | --- | --- | --- | --- | ---: | ---: | ---: | --- |"
            ]
            for item in items {
                let fields = [item.name, item.path, item.purpose.rawValue, item.software, item.volume,
                              size(item.allocatedBytes), size(item.logicalBytes), signed(item.deltaBytes), item.cleanup.rawValue]
                lines.append("| " + fields.map(cell).joined(separator: " | ") + " |")
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }

    public static func export(container: APFSContainerSnapshot, items: [ClassifiedItem], deltas: [DeltaEntry],
                              coverage: CoverageReport, window: TimeWindow, format: ReportFormat,
                              redactPersonalPaths: Bool = true) -> Data {
        let report = Report(container, items, deltas, coverage, window, redactPersonalPaths)
        switch format {
        case .markdown: return Data(report.markdown.utf8)
        case .json:
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
            do { return try encoder.encode(report) }
            catch { return Data(#"{"error":"Unable to encode DiskPulse report"}"#.utf8) }
        }
    }

    public static func exportString(container: APFSContainerSnapshot, items: [ClassifiedItem], deltas: [DeltaEntry],
                                    coverage: CoverageReport, window: TimeWindow, format: ReportFormat,
                                    redactPersonalPaths: Bool = true) -> String {
        let data = export(container: container, items: items, deltas: deltas, coverage: coverage, window: window,
                              format: format, redactPersonalPaths: redactPersonalPaths)
        return String(decoding: data, as: UTF8.self)
    }
}
