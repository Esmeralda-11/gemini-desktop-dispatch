import Darwin
import Foundation
import os

/// Thin stateless newline-delimited JSON-RPC 2.0 MCP shell forwarding all tool calls over `DaemonClient` (`gdd.sock`).
public final class MCPServer: @unchecked Sendable {
    public static let serverName = "gemini-desktop-dispatch"
    public static let serverVersion = Tools.version
    internal enum StdinReadEvent: Sendable { case chunk(Data), eof, idleTimeout, failure(NSError) }

    private let client: DaemonClient
    private let environmentProvider: @Sendable () -> [String: String]
    private let pollTimeoutMs: Int32
    private let writeLock = NSLock()
    private let connectionFallbackSessionId: String
    private let negotiatedClientIdentity: OSAllocatedUnfairLock<DaemonClientIdentity?>

    public init(
        client: DaemonClient = DaemonClient(),
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        pollTimeoutMs: Int32 = 500,
        sessionIdentity: DaemonClientIdentity? = nil
    ) {
        self.client = client
        self.environmentProvider = environmentProvider
        self.pollTimeoutMs = max(10, pollTimeoutMs)
        self.connectionFallbackSessionId = "mcp-\(Darwin.getpid())-\(UUID().uuidString.prefix(8).lowercased())"
        self.negotiatedClientIdentity = OSAllocatedUnfairLock(initialState: sessionIdentity)
    }

    public convenience init(
        engine: GDDEngine,
        environmentProvider: (@Sendable () -> [String: String])? = nil,
        pollTimeoutMs: Int32 = 500,
        sessionIdentity: DaemonClientIdentity? = nil
    ) {
        let envProvider = environmentProvider ?? engine.executor.environmentProvider
        self.init(
            client: .inMemory(engine: engine),
            environmentProvider: envProvider,
            pollTimeoutMs: pollTimeoutMs,
            sessionIdentity: sessionIdentity
        )
    }

    public convenience init(
        executor: ToolExecutor,
        pollTimeoutMs: Int32 = 500,
        sessionIdentity: DaemonClientIdentity? = nil
    ) {
        let engine = GDDEngine(executor: executor)
        self.init(
            engine: engine,
            environmentProvider: executor.environmentProvider,
            pollTimeoutMs: pollTimeoutMs,
            sessionIdentity: sessionIdentity
        )
    }

    public var currentClientIdentity: DaemonClientIdentity {
        if let negotiated = negotiatedClientIdentity.withLock({ $0 }) { return negotiated }
        return DaemonClientIdentity.resolved(
            environment: environmentProvider(),
            fallbackSessionId: connectionFallbackSessionId,
            fallbackIsSynthetic: true
        )
    }

    public func run(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) async {
        Darwin.signal(SIGPIPE, SIG_IGN)
        StderrLog.write("MCP thin client \(Self.serverVersion) started on stdio -> \(client.socketPath).")

        var buffer = Data()
        let chunkSize = 64 * 1024, maxLineBytes = 32 * 1024 * 1024, inputFD = input.fileDescriptor
        let readQueue = DispatchQueue(label: "gdd.mcp.stdin")

        await withTaskGroup(of: Void.self) { group in
            while true {
                let chunk: Data
                switch await pollAndReadChunk(fd: inputFD, maxBytes: chunkSize, timeoutMs: pollTimeoutMs, queue: readQueue) {
                case .idleTimeout: continue
                case .chunk(let data): chunk = data
                case .eof:
                    if !buffer.isEmpty, let trailing = String(data: buffer, encoding: .utf8) {
                        group.addTask { [self] in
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
                    group.addTask { [self] in
                        if let responseLine = await self.handleLine(rawLine) { self.writeLine(responseLine, to: output) }
                    }
                }
            }
            await group.waitForAll()
        }
        StderrLog.write("MCP thin client exiting cleanly on EOF.")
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
                ?? request.params?["sessionId"]?.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nonEmptyExplicitSid = (explicitSid?.isEmpty == false) ? explicitSid : nil
            negotiatedClientIdentity.withLock { current in
                if current == nil {
                    current = DaemonClientIdentity.resolved(
                        environment: environmentProvider(),
                        clientName: clientName,
                        fallbackSessionId: nonEmptyExplicitSid ?? connectionFallbackSessionId,
                        fallbackIsSynthetic: nonEmptyExplicitSid == nil
                    )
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
            let outcome = await client.withIdentity(currentClientIdentity).executeTool(
                name: toolName,
                arguments: params["arguments"] ?? .object([:])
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
