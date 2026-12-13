import Foundation
import QuotaCore
import QuotaInfrastructure
import ProviderAntigravity
import ProviderClaude
@testable import ProviderCodex
import XCTest

final class LinkedSessionTests: XCTestCase {
    private func process(_ pid: Int32, _ parent: Int32, _ name: String) -> SessionProcess {
        SessionProcess(pid: pid, parent: parent, started: UInt64(pid), executable: "/fixture/" + name)
    }

    func testShellParallelCallsAndUnrelatedProcesses() {
        let root = process(10, 1, "codex")
        let children = [process(11,10,"zsh"), process(12,11,"claude"), process(13,11,"agy"),
                        process(14,11,"claude/versions/2.1"), process(15,1,"claude"),
                        process(16,12,"agy"), process(17,11,"notclaude"), process(7,10,"agy")]
        let links = root.links(thread: "A", targets: ["Claude": ClaudeSessionActivityProvider.matches,
            "Antigravity": AntigravityAdapter.matches], children: { _ in children })
        XCTAssertEqual(links.map(\.displayName), ["Claude","Antigravity","Claude"])
        XCTAssertEqual(Set(links.map(\.id)).count, 3)
        XCTAssertTrue(links.allSatisfy { $0.parentThreadID == "A" && $0.model == nil && $0.isExternal })
    }

    func testClaudeToCodexAndDisappearance() {
        let root = process(10, 1, "claude")
        let targets: [String: @Sendable (String) -> Bool] = ["Codex": CodexSessionProcess.matches]
        let links = root.links(thread: "B", targets: targets, children: { _ in [process(11,10,"node"),process(12,11,"codex")] })
        XCTAssertEqual(links.map(\.displayName), ["Codex"])
        XCTAssertTrue(root.links(thread: "B", targets: targets, children: { _ in [] }).isEmpty)
    }

    func testWriterRequiresExactlyOneThreadInConfiguredHome() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = home.appendingPathComponent("thread-writer-locks")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let id = UUID().uuidString
        let first = folder.appendingPathComponent(id + ".lock")
        let another = folder.appendingPathComponent(UUID().uuidString + ".lock")
        try Data().write(to: first)
        try Data().write(to: another)
        let handle = try FileHandle(forReadingFrom: first)
        defer { try? handle.close() }
        XCTAssertEqual(CodexSessionProcess.writerThread(pid: getpid(), folder: folder), id)
        XCTAssertNil(CodexSessionProcess.writerThread(pid: getpid(), folder: home))
        let second = try FileHandle(forReadingFrom: another)
        defer { try? second.close() }
        XCTAssertNil(CodexSessionProcess.writerThread(pid: getpid(), folder: folder))
    }
}
