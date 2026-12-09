import Darwin
import Foundation
import os

/// Newline-delimited JSON-RPC 2.0 MCP server over stdio pipes (RAM-only, logs to stderr).
public final class MCPServer: @unchecked Sendable {
    public static let serverName = "gemini-desktop-dispatch"
    public static let serverVersion = "4.1.0"
    internal enum StdinReadEvent: Sendable { case chunk(Data), eof, idleTimeout, failure(NSError) }

    private let executor: ToolExecutor
    private let injectedHotReloader: BinaryHotReloader?
    private let pollTimeoutMs: Int32
    private let writeLock = NSLock()
    private let connectionFallbackSessionId: String
    private let negotiatedClientIdentity: OSAllocatedUnfairLock<DaemonClientIdentity?>

    public init(
        executor: ToolExecutor,
        hotReloader: BinaryHotReloader? = nil,
        pollTimeoutMs: Int32 = 500,
        sessionIdentity: DaemonClientIdentity? = nil
    ) {
        self.executor = executor
        self.injectedHotReloader = hotReloader
        self.pollTimeoutMs = max(10, pollTimeoutMs)
        self.connectionFallbackSessionId = "mcp-\(Darwin.getpid())-\(UUID().uuidString.prefix(8).lowercased())"
        self.negotiatedClientIdentity = OSAllocatedUnfairLock(initialState: sessionIdentity)
    }

    public var currentClientIdentity: DaemonClientIdentity {
        if let negotiated = negotiatedClientIdentity.withLock({ $0 }) {
            return negotiated
        }
        return DaemonClientIdentity.resolved(
            environment: executor.environmentProvider(),
            fallbackSessionId: connectionFallbackSessionId,
            fallbackIsSynthetic: true
        )
    }

    /// Runs the stdio loop until EOF on `input`, flushing each response immediately and hot-reloading via `execv` when idle.
    public func run(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) async {
        Darwin.signal(SIGPIPE, SIG_IGN)
        StderrLog.write("MCP server \(Self.serverVersion) started on stdio.")

        var buffer = Data()
        let chunkSize = 64 * 1024, maxLineBytes = 32 * 1024 * 1024, inputFD = input.fileDescriptor
        let readQueue = DispatchQueue(label: "gdd.mcp.stdin")
        let inFlight = OSAllocatedUnfairLock<Int>(initialState: 0)
        let isRealStdio = (inputFD == STDIN_FILENO && output.fileDescriptor == STDOUT_FILENO
            && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil)
        let activeReloader = injectedHotReloader ?? (isRealStdio ? BinaryHotReloader.liveForCurrentProcess() : nil)

        await withTaskGroup(of: Void.self) { group in
            while true {
                if let reloader = activeReloader {
                    let count = inFlight.withLock { $0 }
                    if count == 0 && buffer.isEmpty,
                       case .readyToReload(let fp) = reloader.evaluate(inFlightCount: count, bufferIsEmpty: true),
                       !Self.hasPendingInputOrEOF(fd: inputFD) {
                        StderrLog.write("Hot-reloading gdd mcp via execv (ino=\(fp.ino), size=\(fp.size), pid=\(Darwin.getpid())).")
                        _ = reloader.performExecReload(target: fp)
                    }
                }
                let chunk: Data
                switch await pollAndReadChunk(fd: inputFD, maxBytes: chunkSize, timeoutMs: pollTimeoutMs, queue: readQueue) {
                case .idleTimeout: continue
                case .chunk(let data): chunk = data
                case .eof:
                    if !buffer.isEmpty, let trailing = String(data: buffer, encoding: .utf8) {
                        inFlight.withLock { $0 += 1 }
                        group.addTask { [self] in
                            defer { inFlight.withLock { $0 -= 1 } }
                            if let responseLine = await self.handleLine(trailing) { self.writeLine(responseLine, to: output) }
                        }
                    }
                    chunk = Data()
                case .failure(let err):
                    StderrLog.write("stdin read error: \(err.localizedDescription)")
                    chunk = Data()
                }
                if chunk.isEmpty { break }

                buffer.append(chunk)
                if buffer.count > maxLineBytes && buffer.firstIndex(of: 0x0A) == nil {
                    StderrLog.write("stdin line exceeded \(maxLineBytes) bytes; resetting buffer.")
                    buffer.removeAll(keepingCapacity: false)
                    writeLine(encodeResponse(RPCResponse(id: nil, error: RPCErrorPayload(code: RPCCode.invalidRequest, message: "Request line exceeds 32MB limit."))), to: output)
                    continue
                }
                while let newlineIdx = buffer.firstIndex(of: 0x0A) {
                    let rawLine = String(decoding: buffer[..<newlineIdx], as: UTF8.self)
                    buffer.removeSubrange(...newlineIdx)
                    inFlight.withLock { $0 += 1 }
                    group.addTask { [self] in
                        defer { inFlight.withLock { $0 -= 1 } }
                        if let responseLine = await self.handleLine(rawLine) { self.writeLine(responseLine, to: output) }
                    }
                }
            }
            await group.waitForAll()
        }
        StderrLog.write("MCP server exiting cleanly on EOF.")
    }

    internal static func hasPendingInputOrEOF(fd: Int32) -> Bool {
        guard fd >= 0 else { return true }
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let rc = Darwin.poll(&pfd, 1, 0)
            if rc < 0 {
                if errno == EINTR { continue }
                return true
            }
            return rc > 0 && (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0
        }
    }

    private func pollAndReadChunk(fd: Int32, maxBytes: Int, timeoutMs: Int32, queue: DispatchQueue) async -> StdinReadEvent {
        await withCheckedContinuation { continuation in
            queue.async {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                while true {
                    let rc = Darwin.poll(&pfd, 1, timeoutMs)
                    if rc == 0 { continuation.resume(returning: .idleTimeout); return }
                    if rc < 0 {
                        if errno == EINTR { continue }
                        continuation.resume(returning: .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))); return
                    }
                    if (pfd.revents & Int16(POLLNVAL)) != 0 {
                        continuation.resume(returning: .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(EBADF)))); return
                    }
                    break
                }
                var buf = [UInt8](repeating: 0, count: maxBytes)
                while true {
                    let n = Darwin.read(fd, &buf, maxBytes)
                    if n > 0 { continuation.resume(returning: .chunk(Data(buf.prefix(n)))); return }
                    if n == 0 { continuation.resume(returning: .eof); return }
                    if errno == EINTR { continue }
                    if errno == EAGAIN { continuation.resume(returning: .idleTimeout); return }
                    continuation.resume(returning: .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))); return
                }
            }
        }
    }

    /// Processes a single JSON-RPC 2.0 line and returns a single-line JSON response, or `nil` for notifications/blank lines.
    public func handleLine(_ rawLine: String) async -> String? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8) else {
            return encodeResponse(RPCResponse(id: nil, error: RPCErrorPayload(code: RPCCode.parseError, message: "Invalid UTF-8.")))
        }
        let request: RPCRequest
        do { request = try JSONDecoder().decode(RPCRequest.self, from: data) } catch {
            return encodeResponse(RPCResponse(id: nil, error: RPCErrorPayload(code: RPCCode.parseError, message: "Parse error: \(error.localizedDescription)")))
        }
        guard let id = request.id else { return nil }
        if let version = request.jsonrpc, version != "2.0" {
            return encodeResponse(RPCResponse(id: id, error: RPCErrorPayload(code: RPCCode.invalidRequest, message: "Unsupported jsonrpc version '\(version)'.")))
        }

        switch request.method {
        case "initialize":
            let clientVersion = request.params?["protocolVersion"]?.stringValue ?? "2024-11-05"
            let clientName = request.params?["clientInfo"]?.objectValue?["name"]?.stringValue
            let explicitSid = (request.params?["clientInfo"]?.objectValue?["sessionId"]?.stringValue
                ?? request.params?["sessionId"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let nonEmptyExplicitSid = (explicitSid?.isEmpty == false) ? explicitSid : nil
            negotiatedClientIdentity.withLock { current in
                if current == nil {
                    let resolved = DaemonClientIdentity.resolved(
                        environment: executor.environmentProvider(),
                        clientName: clientName,
                        fallbackSessionId: nonEmptyExplicitSid ?? connectionFallbackSessionId,
                        fallbackIsSynthetic: nonEmptyExplicitSid == nil
                    )
                    current = resolved
                }
            }
            return encodeResponse(RPCResponse(id: id, result: .object([
                "protocolVersion": .string(clientVersion), "capabilities": .object(["tools": .object([:])]),
                "serverInfo": .object(["name": .string(Self.serverName), "version": .string(Self.serverVersion)]),
            ])))
        case "ping":
            return encodeResponse(RPCResponse(id: id, result: .object([:])))
        case "tools/list":
            guard let toolsJSON = try? JSONValue.fromEncodable(Tools.definitions) else {
                return encodeResponse(RPCResponse(id: id, error: RPCErrorPayload(code: RPCCode.internalError, message: "Failed to serialize tools.")))
            }
            return encodeResponse(RPCResponse(id: id, result: .object(["tools": toolsJSON])))
        case "tools/call":
            guard let params = request.params, let toolName = params["name"]?.stringValue, !toolName.isEmpty else {
                return encodeResponse(RPCResponse(id: id, error: RPCErrorPayload(code: RPCCode.invalidParams, message: "Missing tool 'name' in params.")))
            }
            let proxyEnabled = GDDDaemonProxy.isEnabled(environment: executor.environmentProvider())
            let outcome = await executor.execute(
                name: toolName,
                arguments: params["arguments"] ?? .object([:]),
                boundIdentity: proxyEnabled ? currentClientIdentity : nil
            )
            return encodeResponse(RPCResponse(id: id, result: .object([
                "content": .array([.object(["type": .string("text"), "text": .string(outcome.payload.prettyPrintedJSONString())])]),
                "isError": .bool(outcome.isError),
            ])))
        default:
            return encodeResponse(RPCResponse(id: id, error: RPCErrorPayload(code: RPCCode.methodNotFound, message: "Method not found: \(request.method)")))
        }
    }

    private func encodeResponse(_ response: RPCResponse) -> String {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(response) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Serialization error"}}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func writeLine(_ line: String, to output: FileHandle) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        writeLock.lock(); defer { writeLock.unlock() }
        try? output.write(contentsOf: data)
    }
}
