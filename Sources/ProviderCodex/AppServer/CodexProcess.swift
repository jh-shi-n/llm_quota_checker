import QuotaCore
import QuotaInfrastructure
import Darwin
import Dispatch
import Foundation

public protocol CodexProcessTransport: AnyObject, Sendable {
    func launch(executable: URL, home: URL) throws
    func send(_ request: CodexRequest) throws
    func readResponses(for ids: Set<Int>, until deadline: Date) throws -> [Int: CodexMessage]
    func cancel()
    func terminate()
    func terminate(until deadline: Date)
}

public extension CodexProcessTransport {
    /// 호환 transport의 취소를 기존 종료 동작으로 연결
    func cancel() {
        terminate()
    }

    /// Compatibility default for deterministic transports that do not own a child process.
    func terminate(until deadline: Date) {
        terminate()
    }
}

/// A line-oriented Foundation.Process transport for `codex app-server`.
/// Each instance owns one process and one isolated CODEX_HOME.
public final class CodexProcess: CodexProcessTransport, @unchecked Sendable {
    private static let gracefulTerminationTimeout: TimeInterval = 0.25
    private static let forcedTerminationTimeout: TimeInterval = 0.25

    private let inheritedEnvironment: [String: String]
    private var process: Process?
    private var processGroup: pid_t?
    private var inputPipe: Pipe?
    private var outputPipe: Pipe?
    private var errorPipe: Pipe?
    private var workingDirectoryURL: URL?
    private var resourcesCleanedUp = true
    private var decoder = CodexLineDecoder()
    private let cancellationLock = NSLock()
    private var cancellationRequested = false

    public init() {
        self.inheritedEnvironment = ProcessInfo.processInfo.environment
    }

    init(inheritedEnvironment: [String: String]) {
        self.inheritedEnvironment = inheritedEnvironment
    }

    deinit {
        terminate()
    }

    public func launch(executable: URL, home: URL) throws {
        guard process == nil else { throw CodexProcessError.launchFailed("Process already launched") }

        let workingDirectoryURL = try makeWorkingDirectory()
        self.workingDirectoryURL = workingDirectoryURL
        resourcesCleanedUp = false

        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()

        process.executableURL = executable
        process.arguments = ["app-server"]
        var environment = inheritedEnvironment
        environment["PATH"] = CLIPathDiscovery.childPath(
            inheritedPath: environment["PATH"],
            executable: executable
        )
        environment["CODEX_HOME"] = home.standardizedFileURL.path
        environment["PWD"] = workingDirectoryURL.path
        process.environment = environment
        process.currentDirectoryURL = workingDirectoryURL
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        self.process = process
        self.inputPipe = inputPipe
        self.outputPipe = outputPipe
        self.errorPipe = errorPipe

        do {
            try process.run()
            processGroup = ProcessGroupTermination.group(of: process)
            try? inputPipe.fileHandleForReading.close()
            try? outputPipe.fileHandleForWriting.close()
            try? errorPipe.fileHandleForWriting.close()
            try setNonBlocking(outputPipe.fileHandleForReading)
            try setNonBlocking(errorPipe.fileHandleForReading)
            errorPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                self?.drainStandardError(handle)
            }
        } catch {
            let launchError: CodexProcessError
            if let error = error as? CodexProcessError {
                launchError = error
            } else {
                launchError = .launchFailed(error.localizedDescription)
            }
            terminate(until: Date().addingTimeInterval(0.25))
            throw launchError
        }
    }

    public func send(_ request: CodexRequest) throws {
        guard process != nil, let input = inputPipe?.fileHandleForWriting else {
            throw CodexProcessError.notRunning
        }
        do {
            try input.write(contentsOf: request.encodedLine())
        } catch {
            throw CodexProcessError.writeFailed(error.localizedDescription)
        }
    }

    public func readResponses(for ids: Set<Int>, until deadline: Date) throws -> [Int: CodexMessage] {
        guard !ids.isEmpty else { return [:] }
        guard let process, let output = outputPipe?.fileHandleForReading else {
            throw CodexProcessError.notRunning
        }

        var responses: [Int: CodexMessage] = [:]
        while responses.count < ids.count {
            if isCancellationRequested { throw CodexProcessError.cancelled }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw CodexProcessError.timeout }

            // Wait on the descriptor itself. A readability handler can be delayed when
            // the dispatch pool is busy, even after EOF or a complete response.
            var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&descriptor, 1, Int32(max(1, min(remaining * 1000, 40))))
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { throw CodexProcessError.readFailed("Codex pipe polling failed") }
            if isCancellationRequested { throw CodexProcessError.cancelled }

            switch try readAvailable(from: output) {
            case let .data(data):
                for message in try decode(data) {
                    if let id = message.id, ids.contains(id) {
                        responses[id] = message
                    }
                }
                if responses.count == ids.count { return responses }
            case .wouldBlock:
                // Readability can be a stale/spurious signal. The descriptor is
                // non-blocking, so polling again cannot exceed the deadline.
                continue
            case .endOfFile:
                for message in try finishDecoding() {
                    if let id = message.id, ids.contains(id) {
                        responses[id] = message
                    }
                }
                if responses.count == ids.count { return responses }
                guard !process.isRunning else {
                    throw CodexProcessError.readFailed("Codex output closed before process exit")
                }
                throw CodexProcessError.processExited(process.terminationStatus)
            }
        }
        return responses
    }

    private func decode(_ data: Data) throws -> [CodexMessage] {
        do {
            return try decoder.append(data)
        } catch let error as CodexLineDecoderError {
            decoder.reset()
            throw CodexProcessError.readFailed(error.localizedDescription)
        }
    }

    private func finishDecoding() throws -> [CodexMessage] {
        do {
            return try decoder.finish()
        } catch let error as CodexLineDecoderError {
            decoder.reset()
            throw CodexProcessError.readFailed(error.localizedDescription)
        }
    }

    /// Stops the process and closes all pipe handles. Safe to call repeatedly.
    public func terminate() {
        terminate(until: Date().addingTimeInterval(Self.gracefulTerminationTimeout))
    }

    /// 읽기 대기를 깨우고 종료 책임을 조회 worker에 맡김
    public func cancel() {
        cancellationLock.lock()
        cancellationRequested = true
        cancellationLock.unlock()
    }

    /// Sends SIGTERM, then force-kills an uncooperative child. Both waits are
    /// bounded by the caller's deadline and explicit short termination windows.
    public func terminate(until deadline: Date) {
        guard !resourcesCleanedUp else { return }

        if let process {
            ProcessGroupTermination.terminate(process, group: processGroup,
                until: min(deadline, Date().addingTimeInterval(Self.gracefulTerminationTimeout + Self.forcedTerminationTimeout)))
        }
        processGroup = nil

        cleanupResources()
        process = nil
    }

    private var isCancellationRequested: Bool {
        cancellationLock.lock()
        defer { cancellationLock.unlock() }
        return cancellationRequested
    }

    private enum NonBlockingRead {
        case data(Data)
        case wouldBlock
        case endOfFile
    }

    private func makeWorkingDirectory() throws -> URL {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .standardizedFileURL
            .appendingPathComponent("codex-process-" + UUID().uuidString, isDirectory: true)
        let attributes: [FileAttributeKey: Any] = [
            .posixPermissions: NSNumber(value: Int16(0o700)),
        ]
        var created = false

        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: false,
                attributes: attributes
            )
            created = true
            try fileManager.setAttributes(attributes, ofItemAtPath: directory.path)
            return directory
        } catch {
            if created {
                try? fileManager.removeItem(at: directory)
            }
            throw CodexProcessError.launchFailed("Unable to create Codex working directory: " + error.localizedDescription)
        }
    }

    private func setNonBlocking(_ handle: FileHandle) throws {
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0 else {
            throw CodexProcessError.launchFailed("Unable to inspect Codex pipe: \(String(cString: strerror(errno)))")
        }
        guard fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw CodexProcessError.launchFailed("Unable to configure Codex pipe: \(String(cString: strerror(errno)))")
        }
    }

    private func readAvailable(from handle: FileHandle) throws -> NonBlockingRead {
        var bytes = [UInt8](repeating: 0, count: 65_536)
        let count = bytes.withUnsafeMutableBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return 0 }
            return Darwin.read(handle.fileDescriptor, baseAddress, rawBuffer.count)
        }
        if count > 0 {
            return .data(Data(bytes[0..<count]))
        }
        if count == 0 {
            return .endOfFile
        }
        if errno == EAGAIN || errno == EWOULDBLOCK {
            return .wouldBlock
        }
        throw CodexProcessError.readFailed("Unable to read Codex output: \(String(cString: strerror(errno)))")
    }

    private func drainStandardError(_ handle: FileHandle) {
        while true {
            guard let result = try? readAvailable(from: handle) else { return }
            switch result {
            case .data:
                continue
            case .wouldBlock, .endOfFile:
                return
            }
        }
    }

    private func cleanupResources() {
        guard !resourcesCleanedUp else { return }
        resourcesCleanedUp = true

        process?.terminationHandler = nil
        errorPipe?.fileHandleForReading.readabilityHandler = nil
        for handle in [
            inputPipe?.fileHandleForWriting,
            outputPipe?.fileHandleForReading,
            errorPipe?.fileHandleForReading,
        ].compactMap({ $0 }) {
            try? handle.close()
        }
        inputPipe = nil
        outputPipe = nil
        errorPipe = nil

        if let workingDirectoryURL {
            try? FileManager.default.removeItem(at: workingDirectoryURL)
            self.workingDirectoryURL = nil
        }
    }
}
