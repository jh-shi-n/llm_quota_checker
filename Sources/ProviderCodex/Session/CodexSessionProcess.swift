import Darwin
import Foundation
import QuotaInfrastructure

package enum CodexSessionProcess {
    package static func matches(_ executable: String) -> Bool {
        executable.hasSuffix("/codex")
    }

    /// A multiplexed app-server cannot identify which of its threads launched a command.
    package static func roots(home: URL, visible: Set<String>) -> [String: SessionProcess] {
        let folder = home.appendingPathComponent("thread-writer-locks").resolvingSymlinksInPath()
        var candidates = [String: [SessionProcess]]()
        for process in SessionProcess.owned(named: "codex") where matches(process.executable) {
            guard let thread = writerThread(pid: process.pid, folder: folder),
                  visible.contains(thread), SessionProcess.read(process.pid) == process else { continue }
            candidates[thread, default: []].append(process)
        }
        return candidates.compactMapValues { $0.count == 1 ? $0.first : nil }
    }

    /// Only compare file names of open writer locks. No session file contents are read.
    static func writerThread(pid: Int32, folder: URL) -> String? {
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: 1024)
        let stride = MemoryLayout<proc_fdinfo>.stride
        let capacity = Int32(files.count * stride)
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, capacity)
        guard bytes > 0, bytes < capacity else { return nil }
        var ids = Set<String>()
        for file in files.prefix(Int(bytes) / stride) where file.proc_fdtype == PROX_FDTYPE_VNODE {
            var vnode = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout.size(ofValue: vnode))
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, size) == size else { continue }
            let path = withUnsafeBytes(of: &vnode.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard path.hasSuffix(".lock") else { continue }
            let url = URL(fileURLWithPath: path)
            let id = url.deletingPathExtension().lastPathComponent
            guard UUID(uuidString: id) != nil else { continue }
            guard url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path else { return nil }
            ids.insert(id)
        }
        return ids.count == 1 ? ids.first : nil
    }
}
