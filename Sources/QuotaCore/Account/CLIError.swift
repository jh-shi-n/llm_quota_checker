import Foundation
public enum CodexProcessError: Error, Equatable, Sendable {
    case notRunning
    case launchFailed(String)
    case writeFailed(String)
    case readFailed(String)
    case processExited(Int32)
    case timeout
    case cancelled
}
