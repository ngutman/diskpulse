import Foundation
import XCTest

final class ChangelogScriptTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DiskPulseTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    private var scriptPath: String {
        repoRoot.appendingPathComponent("scripts/changelog.sh").path
    }

    private struct CommandResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private func runChangelog(_ args: [String]) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["bash", scriptPath] + args
        process.currentDirectoryURL = repoRoot

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return CommandResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self)
        )
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dp-changelog-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func samplePlistXML(version: String = "0.3.0", build: String = "3") -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleShortVersionString</key>
            <string>\(version)</string>
            <key>CFBundleVersion</key>
            <string>\(build)</string>
        </dict>
        </plist>
        """
    }

    func testRepoChangelogPassesCheckAndReadsExistingVersion() throws {
        let checkResult = try runChangelog(["check"])
        XCTAssertEqual(checkResult.exitCode, 0, "stderr: \(checkResult.stderr)")

        let readResult = try runChangelog(["read", "v0.3.0"])
        XCTAssertEqual(readResult.exitCode, 0, "stderr: \(readResult.stderr)")
        XCTAssertTrue(readResult.stdout.contains("### Changed"))
        XCTAssertTrue(readResult.stdout.contains("### Fixed"))
    }

    func testCheckRejectsMalformedFutureEmptyDuplicateAndUnreleasedAtRelease() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let changelogURL = dir.appendingPathComponent("CHANGELOG.md")

        // 1. Future date rejected
        try """
        # Changelog

        ## [0.4.0] — 2026-12-30

        ### Fixed
        - Something.
        """.write(to: changelogURL, atomically: true, encoding: .utf8)
        let futureRes = try runChangelog(["check", "--changelog", changelogURL.path, "--today", "2026-12-23"])
        XCTAssertNotEqual(futureRes.exitCode, 0)
        XCTAssertTrue(futureRes.stderr.contains("in the future"))

        // 2. Invalid calendar date rejected
        try """
        # Changelog

        ## [0.4.0] — 2026-02-30

        ### Fixed
        - Something.
        """.write(to: changelogURL, atomically: true, encoding: .utf8)
        let invalidDateRes = try runChangelog(["check", "--changelog", changelogURL.path, "--today", "2026-12-23"])
        XCTAssertNotEqual(invalidDateRes.exitCode, 0)
        XCTAssertTrue(invalidDateRes.stderr.contains("Invalid release date"))

        // 3. Empty section rejected
        try """
        # Changelog

        ## [0.4.0] — 2026-12-23

        ## [0.3.0] — 2026-12-22

        ### Fixed
        - Older fix.
        """.write(to: changelogURL, atomically: true, encoding: .utf8)
        let emptyRes = try runChangelog(["check", "--changelog", changelogURL.path, "--today", "2026-12-23"])
        XCTAssertNotEqual(emptyRes.exitCode, 0)
        XCTAssertTrue(emptyRes.stderr.contains("Empty changelog section"))

        // 4. Duplicate version rejected
        try """
        # Changelog

        ## [0.3.0] — 2026-12-23

        ### Fixed
        - First.

        ## [0.3.0] — 2026-12-22

        ### Fixed
        - Second.
        """.write(to: changelogURL, atomically: true, encoding: .utf8)
        let dupRes = try runChangelog(["check", "--changelog", changelogURL.path, "--today", "2026-12-23"])
        XCTAssertNotEqual(dupRes.exitCode, 0)
        XCTAssertTrue(dupRes.stderr.contains("Duplicate version"))

        // 5. Unreleased allowed in general check, rejected when --version is specified
        try """
        # Changelog

        ## [Unreleased]

        ### Added
        - Pending work.

        ## [0.3.0] — 2026-12-23

        ### Fixed
        - Released work.
        """.write(to: changelogURL, atomically: true, encoding: .utf8)
        let generalRes = try runChangelog(["check", "--changelog", changelogURL.path, "--today", "2026-12-23"])
        XCTAssertEqual(generalRes.exitCode, 0, "stderr: \(generalRes.stderr)")

        let releaseRes = try runChangelog(["check", "--changelog", changelogURL.path, "--version", "0.3.0", "--today", "2026-12-23"])
        XCTAssertNotEqual(releaseRes.exitCode, 0)
        XCTAssertTrue(releaseRes.stderr.contains("Unreleased"))
    }

    func testReleaseWithNotesFileUpdatesChangelogAndBumpsPlist() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let changelogURL = dir.appendingPathComponent("CHANGELOG.md")
        let plistURL = dir.appendingPathComponent("Info.plist")
        let notesURL = dir.appendingPathComponent("notes.md")

        try """
        # Changelog

        All notable changes to DiskPulse are documented in this file.

        ## [0.3.0] — 2026-12-22

        ### Fixed
        - Prior release fix.
        """.write(to: changelogURL, atomically: true, encoding: .utf8)

        try samplePlistXML(version: "0.3.0", build: "3")
            .write(to: plistURL, atomically: true, encoding: .utf8)

        try """
        ### Fixed
        - Show 'Not in latest scan' for absent baseline movers (`~/foo\\bar`).
        """.write(to: notesURL, atomically: true, encoding: .utf8)

        let res = try runChangelog([
            "release", "0.4.0",
            "--changelog", changelogURL.path,
            "--plist", plistURL.path,
            "--notes-file", notesURL.path,
            "--date", "2026-12-23"
        ])
        XCTAssertEqual(res.exitCode, 0, "stdout: \(res.stdout)\nstderr: \(res.stderr)")

        let readRes = try runChangelog(["read", "0.4.0", "--changelog", changelogURL.path])
        XCTAssertEqual(readRes.exitCode, 0, "stderr: \(readRes.stderr)")
        XCTAssertTrue(readRes.stdout.contains("absent baseline movers (`~/foo\\bar`)"))

        let plistData = try Data(contentsOf: plistURL)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        )
        XCTAssertEqual(plist["CFBundleShortVersionString"] as? String, "0.4.0")
        XCTAssertEqual(plist["CFBundleVersion"] as? String, "4")
    }

    func testReleasePromotesUnreleasedSectionInPlace() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let changelogURL = dir.appendingPathComponent("CHANGELOG.md")
        try """
        # Changelog

        ## [Unreleased]

        ### Added
        - Automated changelog release flow.

        ## [0.3.0] — 2026-12-22

        ### Fixed
        - Prior release fix.
        """.write(to: changelogURL, atomically: true, encoding: .utf8)

        let res = try runChangelog([
            "release", "0.4.0",
            "--changelog", changelogURL.path,
            "--date", "2026-12-23",
            "--no-bump-plist"
        ])
        XCTAssertEqual(res.exitCode, 0, "stderr: \(res.stderr)")

        let updated = try String(contentsOf: changelogURL, encoding: .utf8)
        XCTAssertFalse(updated.contains("## [Unreleased]"))
        XCTAssertTrue(updated.contains("## [0.4.0] — 2026-12-23"))
        XCTAssertTrue(updated.contains("Automated changelog release flow."))
    }

    func testDraftProducesValidChangelogMarkdown() throws {
        let res = try runChangelog(["draft", "0.4.0", "--date", "2026-12-23"])
        XCTAssertEqual(res.exitCode, 0, "stderr: \(res.stderr)")
        XCTAssertTrue(res.stdout.hasPrefix("## [0.4.0] — 2026-12-23"))
        XCTAssertTrue(res.stdout.contains("### "))
    }
}
