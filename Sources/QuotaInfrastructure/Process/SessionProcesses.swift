import Darwin
import Foundation
import QuotaCore

/// Local process metadata only. Never request argv, environment or command output.
package struct SessionProcess: Equatable, Sendable {
    package let pid: Int32
    package let parent: Int32
    package let started: UInt64
    package let executable: String

    package init(pid: Int32, parent: Int32, started: UInt64, executable: String) {
        self.pid = pid
        self.parent = parent
        self.started = started
        self.executable = executable
    }

    package static func read(_ pid: Int32) -> Self? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid() else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return Self(pid: pid, parent: Int32(info.pbi_ppid),
                    started: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
                    executable: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }

    package static func owned(named name: String) -> [Self] {
        var ids = [Int32](repeating: 0, count: 8192)
        let size = Int32(ids.count * MemoryLayout<Int32>.stride)
        guard proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &ids, size) > 0 else { return [] }
        return ids.filter { $0 > 1 }.compactMap { id in
            var bytes = [CChar](repeating: 0, count: 64)
            guard proc_name(id, &bytes, 64) > 0, bytes.starts(with: name.utf8CString) else { return nil }
            return read(id)
        }
    }

    package static func children(of pid: Int32) -> [Self] {
        var ids = [Int32](repeating: 0, count: 64)
        let size = Int32(ids.count * MemoryLayout<Int32>.stride)
        guard proc_listchildpids(pid, &ids, size) > 0 else { return [] }
        return ids.filter { $0 > 1 }.compactMap(read).filter { $0.parent == pid }
    }

    /// Follow shell/launcher layers, stopping at the nearest recognized CLI.
    package func links(thread: String, targets: [String: @Sendable (String) -> Bool],
                       verified: [Int32: (process: SessionProcess, id: String, label: String, status: SessionActivityStatus)]? = nil,
                       children: (Int32) -> [Self] = Self.children) -> [SessionActivityAgent] {
        var seen: Set<Int32> = [pid]
        var result = [SessionActivityAgent]()
        var pending = [(self, 0)]
        while let (node, depth) = pending.popLast(), seen.count <= 128, !Task.isCancelled {
            for child in children(node.pid) where child.parent == node.pid && child.started >= node.started {
                guard seen.insert(child.pid).inserted else { continue }
                let matches = targets.filter { $0.value(child.executable) }
                if matches.count == 1, let label = matches.keys.first {
                    if let verified {
                        guard let target = verified[child.pid], target.process == child else { continue }
                        result.append(.init(threadID: target.id, parentThreadID: thread, taskName: target.label,
                                            status: target.status, isExternal: true))
                        continue
                    }
                    let id = "external:\(thread):\(child.pid):\(child.started)"
                    result.append(SessionActivityAgent(threadID: id, parentThreadID: thread,
                                                       taskName: label, status: .working, isExternal: true))
                } else if depth < 6, ["sh","bash","zsh","fish","env","node","python3","timeout","sandbox-exec"]
                            .contains(URL(fileURLWithPath: child.executable).lastPathComponent) {
                    pending.append((child, depth + 1))
                }
            }
        }
        return result.sorted { $0.threadID < $1.threadID }
    }
}
