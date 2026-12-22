import Darwin
import Foundation

/// Built with the scanner by benchmark-scanner.sh. Print aggregate measurements only.
@main
struct ScannerBenchmark {
    static func main() async throws {
        let build = CommandLine.arguments[1]
        let volume = CommandLine.arguments[2], path = CommandLine.arguments[3]
        var options = FileScanOptions(rootPath: path, volumeName: volume, maxDetailDepth: 12)
        options.retainInodes = true
        var load = 0.0
        _ = getloadavg(&load, 1)
        let before = usage()
        let start = ProcessInfo.processInfo.systemUptime
        let result = try await FastFileScanner().scan(options: options, onProgress: { _, _ in })
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let after = usage()

        precondition(Set(result.nodes.map(\.path)).count == result.nodes.count)
        precondition(result.nodes.reduce(0) { $0 + $1.fileCount } == result.totalFilesVisited)
        precondition(result.nodes.reduce(0) { $0 + $1.logicalBytes } == result.totalLogicalBytes)
        precondition(result.nodes.reduce(0) { $0 + $1.allocatedBytes } == result.totalAllocatedBytes)
        let singles = result.ownership?.buckets.values.reduce(0) { $0 + $1.singles.count } ?? 0
        let links = result.ownership?.buckets.values.reduce(0) { $0 + $1.links.count } ?? 0
        let timing = String(format: "wall=%.4f user=%.4f sys=%.4f load=%.1f peakMiB=%.1f", elapsed,
                            after.user - before.user, after.system - before.system, load, after.peakMiB)
        print("\(build) \(volume) \(timing) singles=\(singles) links=\(links) files=\(result.totalFilesVisited) "
            + "rows=\(result.nodes.count) allocated=\(result.totalAllocatedBytes) logical=\(result.totalLogicalBytes) "
            + "dedup=\(result.hardLinkSavedBytes) cloud=\(result.datalessFileCount) "
            + "limited=\(result.permissionLimited.count) thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
    }

    private static func usage() -> (user: Double, system: Double, peakMiB: Double) {
        var r = rusage()
        getrusage(RUSAGE_SELF, &r)
        func seconds(_ value: timeval) -> Double {
            Double(value.tv_sec) + Double(value.tv_usec) / 1e6
        }
        return (seconds(r.ru_utime), seconds(r.ru_stime), Double(r.ru_maxrss) / 1_048_576)
    }
}
