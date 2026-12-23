import Darwin
import Foundation

/// Head-to-head Swift benchmark matching Experimental/BloodCore/src/bench_main.blood
@main
struct SwiftBenchMain {
    static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count >= 1 else {
            fputs("Usage: swift-bench <scan|rules|deltas> ...\n", stderr)
            exit(64)
        }
        let mode = args[0]
        if mode == "scan", args.count >= 3 {
            let label = args[1]
            let root = args[2]
            let opts = FileScanOptions(
                rootPath: root,
                volumeName: "Corpus",
                maxDetailDepth: 12,
                minSeparateNodeBytes: 50_000_000,
                maxTrackedLargeFiles: 50,
                excludedPrefixes: [],
                throttleIO: false
            )
            let before = timing()
            let res = try await FastFileScanner().scan(options: opts, onProgress: nil)
            let after = timing()
            let wall = after.wall - before.wall
            let user = after.user - before.user
            let sys = after.sys - before.sys
            print("\(label) wall=\(String(format: "%.6f", wall)) user=\(String(format: "%.6f", user)) sys=\(String(format: "%.6f", sys)) peakMiB=\(String(format: "%.2f", after.peakMiB)) files=\(res.totalFilesVisited) rows=\(res.nodes.count) allocated=\(res.totalAllocatedBytes) logical=\(res.totalLogicalBytes) dedup=\(res.hardLinkSavedBytes) cloud=\(res.datalessFileCount) limited=\(res.permissionLimited.count)")
        } else if mode == "rules" {
            let iters = 10_000
            let paths = [
                "/Users/demo/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw",
                "/Users/demo/Library/Developer/Xcode/DerivedData/App-abc123",
                "/Users/demo/.cache/huggingface/hub/models--demo--Llama-3-70B-GGUF",
                "/Users/demo/Pictures/Photos Library.photoslibrary",
                "/Users/demo/Library/pnpm/store/v3/files",
                "/Users/demo/projects/web-app/node_modules",
                "/opt/homebrew/Cellar/ffmpeg/7.0",
                "/private/var/db/uuidtext",
                "/Users/demo/Documents/report.pdf",
                "/Applications/Visual Studio Code.app"
            ]
            let engine = RuleEngine(homeDirectory: "/Users/demo", enableGitContentInspection: false)
            let before = timing()
            var checksum = 0
            for _ in 0..<iters {
                for p in paths {
                    let node = ScannedNode(path: p, displayName: "item", allocatedBytes: 4096, logicalBytes: 4096, fileCount: 1, isDirectory: true)
                    let c = engine.classify(node: node)
                    checksum += c.software.utf8.count
                }
            }
            let after = timing()
            print("swift-rules count=100000 wall=\(String(format: "%.6f", after.wall - before.wall)) user=\(String(format: "%.6f", after.user - before.user)) peakMiB=\(String(format: "%.2f", after.peakMiB)) checksum=\(checksum)")
        } else if mode == "deltas" {
            let n = 2000
            var cur: [ClassifiedItem] = []
            var base: [String: Int64] = [:]
            cur.reserveCapacity(n)
            base.reserveCapacity(n)
            for i in 0..<n {
                let id = "/Users/demo/projects/repo-\(i)/build"
                cur.append(ClassifiedItem(
                    id: id, name: "build", path: id,
                    allocatedBytes: Int64((i + 1) * 4096), logicalBytes: Int64((i + 1) * 4096),
                    purpose: .development, software: "Projects & workspaces", location: "Projects & workspace",
                    cleanup: .reviewProjects, volume: "Data", safetyNote: "", apfsCaveat: "",
                    attribution: ProcessAttribution(confidence: .pathOwner, ownerLabel: "Projects")
                ))
                if i % 5 != 0 {
                    base[id] = Int64(i * 4096)
                }
            }
            let before = timing()
            var totalRows = 0
            for _ in 0..<50 {
                let out = DeltaEngine.computeDeltas(current: cur, baseline: base, window: .h2, includeUnchanged: false)
                totalRows += out.count
            }
            let after = timing()
            print("swift-deltas iters=50 items=2000 wall=\(String(format: "%.6f", after.wall - before.wall)) user=\(String(format: "%.6f", after.user - before.user)) peakMiB=\(String(format: "%.2f", after.peakMiB)) totalRows=\(totalRows)")
        }
    }

    private static func timing() -> (wall: Double, user: Double, sys: Double, peakMiB: Double) {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        let wall = Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
        var r = rusage()
        getrusage(RUSAGE_SELF, &r)
        let user = Double(r.ru_utime.tv_sec) + Double(r.ru_utime.tv_usec) / 1e6
        let sys = Double(r.ru_stime.tv_sec) + Double(r.ru_stime.tv_usec) / 1e6
        return (wall, user, sys, Double(r.ru_maxrss) / 1_048_576.0)
    }
}
