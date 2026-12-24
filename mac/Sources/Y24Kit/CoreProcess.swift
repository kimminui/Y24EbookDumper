import Foundation

/// The Python capture core, running as a child process. Callbacks arrive on the main thread, in order.
public final class CoreProcess: @unchecked Sendable {
    public struct Location: Sendable {
        public let python: URL, bridge: URL, project: URL
        public init(project: URL, bridge override: URL? = nil) {
            self.project = project
            python = project.appending(path: ".venv-1/bin/python")
            bridge = override ?? project.appending(path: "mac/bridge.py")
        }
    }

    private let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
    private var buffer = LineBuffer()          // touched only by the stdout handler
    private let lock = NSLock()
    private var errorTail = Data()

    public init() {}
    public var isRunning: Bool { process.isRunning }

    public func launch(_ at: Location, onEvent: @escaping @MainActor @Sendable (CoreEvent) -> Void,
                       onExit: @escaping @MainActor @Sendable (_ status: Int32, _ errors: String) -> Void) throws {
        process.executableURL = at.python
        process.arguments = ["-u", at.bridge.path, at.project.path]
        process.currentDirectoryURL = at.project
        var env = ProcessInfo.processInfo.environment
        env["PYTHONDONTWRITEBYTECODE"] = "1"; env["PYTHONUTF8"] = "1"
        process.environment = env
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty, let self else { handle.readabilityHandler = nil; return }
            for line in self.buffer.feed(chunk) {
                let event = decodeEvent(line)
                DispatchQueue.main.async { MainActor.assumeIsolated { onEvent(event) } }
            }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in   // undrained, it would block Python
            let chunk = handle.availableData
            guard !chunk.isEmpty, let self else { handle.readabilityHandler = nil; return }
            self.lock.withLock { self.errorTail = Data((self.errorTail + chunk).suffix(4000)) }
        }
        process.terminationHandler = { [weak self] p in
            let tail = self.map { me in me.lock.withLock { String(decoding: me.errorTail, as: UTF8.self) } } ?? ""
            let status = p.terminationStatus
            DispatchQueue.main.async { MainActor.assumeIsolated { onExit(status, tail) } }
        }
        try process.run()
    }

    public func send(_ command: [String: any Sendable]) throws {
        var line = try JSONSerialization.data(withJSONObject: command)
        line.append(10)
        try input.fileHandleForWriting.write(contentsOf: line)
    }

    /// End of input is the shutdown request: the core detaches from the viewer, finishes files and exits.
    public func close() { try? input.fileHandleForWriting.close() }
}
