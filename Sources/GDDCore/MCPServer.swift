import Darwin
import Foundation
import os

public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int.self) {
            self = .int(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? c.decode([String: JSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
    public var stringValue: String? { if case .string(let s) = self { return s } else { return nil } }
    public var boolValue: Bool? { if case .bool(let b) = self { return b } else { return nil } }
    public var arrayValue: [JSONValue]? { if case .array(let a) = self { return a } else { return nil } }
    public var objectValue: [String: JSONValue]? { if case .object(let o) = self { return o } else { return nil } }
    public subscript(key: String) -> JSONValue? { objectValue?[key] }
    public var intValue: Int? {
        if case .int(let i) = self { return i }
        if case .double(let d) = self, d.isFinite, let exact = Int(exactly: d) { return exact }
        return nil
    }
    public var containsNulDeep: Bool {
        switch self {
        case .null, .bool, .int, .double: false
        case .string(let s): s.contains("\0")
        case .array(let a): a.contains(where: \.containsNulDeep)
        case .object(let o): o.contains { $0.key.contains("\0") || $0.value.containsNulDeep }
        }
    }

    public func prettyPrintedJSONString() -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return (try? enc.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    public static func fromEncodable<T: Encodable>(_ value: T) throws -> JSONValue {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return try JSONDecoder().decode(JSONValue.self, from: try enc.encode(value))
    }

    public static func strings(_ values: [String]) -> JSONValue {
        .array(values.map(JSONValue.string))
    }
}

extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral
{
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(stringLiteral value: String) { self = .string(value) }
}

public enum RPCId: Codable, Sendable, Equatable {
    case int(Int)
    case string(String)
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) {
            self = .int(i)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "RPC id must be int or string")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .int(let i): try c.encode(i)
        case .string(let s): try c.encode(s)
        }
    }
}

public struct RPCRequest: Codable, Sendable {
    public var jsonrpc: String? = "2.0"
    public var id: RPCId? = nil
    public var method: String
    public var params: JSONValue? = nil
}

public struct RPCErrorPayload: Codable, Sendable, Equatable {
    public var code: Int
    public var message: String
    public var data: JSONValue? = nil
}

public struct RPCResponse: Codable, Sendable, Equatable {
    public var jsonrpc: String = "2.0"
    public var id: RPCId?
    public var result: JSONValue?
    public var error: RPCErrorPayload?

    public init(id: RPCId?, result: JSONValue) {
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: RPCId?, error: RPCErrorPayload) {
        self.id = id
        self.result = nil
        self.error = error
    }
}

public enum RPCCode {
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603
}

public enum StderrLog {
    public static func write(_ message: String) {
        if let data = "[gdd] \(Security.scrubSecrets(message))\n".data(using: .utf8) {
            try? FileHandle.standardError.write(contentsOf: data)
        }
    }
}

public final class MCPServer: @unchecked Sendable {
    public static let serverName = "gemini-desktop-dispatch"
    public static let serverVersion = Tools.version

    internal enum StdinReadEvent: Sendable {
        case chunk(Data)
        case eof, idleTimeout
        case failure(NSError)
    }

    private enum ParsedLineAction {
        case ignore
        case immediate(String)
        case toolCall(id: RPCId, name: String, arguments: JSONValue, identity: DaemonClientIdentity)
    }
    private let client: DaemonClient, environmentProvider: @Sendable () -> [String: String], pollTimeoutMs: Int32
    private let writeLock = OSAllocatedUnfairLock<Void>(initialState: ()), connectionFallbackSessionId: String,
        negotiatedClientIdentity: OSAllocatedUnfairLock<DaemonClientIdentity?>

    public init(
        client: DaemonClient = DaemonClient(),
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        pollTimeoutMs: Int32 = 500, sessionIdentity: DaemonClientIdentity? = nil
    ) {
        self.client = client
        self.environmentProvider = environmentProvider
        self.pollTimeoutMs = max(10, pollTimeoutMs)
        self.connectionFallbackSessionId = "mcp-\(Darwin.getpid())-\(String.lowerUUID(prefix: 8))"
        self.negotiatedClientIdentity = OSAllocatedUnfairLock(initialState: sessionIdentity)
    }
    public convenience init(
        engine: GDDEngine, environmentProvider: (@Sendable () -> [String: String])? = nil, pollTimeoutMs: Int32 = 500,
        sessionIdentity: DaemonClientIdentity? = nil
    ) {
        self.init(
            client: .inMemory(engine: engine),
            environmentProvider: environmentProvider ?? engine.executor.environmentProvider,
            pollTimeoutMs: pollTimeoutMs, sessionIdentity: sessionIdentity)
    }
    public convenience init(
        executor: ToolExecutor, pollTimeoutMs: Int32 = 500, sessionIdentity: DaemonClientIdentity? = nil
    ) {
        self.init(
            engine: GDDEngine(executor: executor), environmentProvider: executor.environmentProvider,
            pollTimeoutMs: pollTimeoutMs, sessionIdentity: sessionIdentity)
    }
    public var currentClientIdentity: DaemonClientIdentity {
        negotiatedClientIdentity.withLock({ $0 })
            ?? DaemonClientIdentity.resolved(
                environment: environmentProvider(), fallbackSessionId: connectionFallbackSessionId,
                fallbackIsSynthetic: true)
    }

    public func run(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) async {
        Darwin.signal(SIGPIPE, SIG_IGN)
        var buffer = Data()
        var discardingOversizedLine = false
        var unreaped = 0
        let maxLineBytes = 32 * 1024 * 1024
        let inputFD = input.fileDescriptor
        let readQueue = DispatchQueue(label: "gdd.mcp.stdin")
        let finishedTasks = OSAllocatedUnfairLock(initialState: 0)
        await withTaskGroup(of: Void.self) { group in
            func writeOversizedError() {
                writeLine(rpcError(nil, RPCCode.invalidRequest, "Request line exceeds 32MB limit."), to: output)
            }
            func dispatchParsed(_ rawLine: String) {
                switch classifyAndHandleSync(rawLine) {
                case .ignore: break
                case .immediate(let resp): writeLine(resp, to: output)
                case .toolCall(let id, let name, let args, let identity):
                    unreaped += 1
                    group.addTask { [self] in
                        defer { finishedTasks.withLock { $0 += 1 } }
                        writeLine(
                            await executeToolCall(id: id, name: name, arguments: args, identity: identity), to: output)
                    }
                }
            }
            while !Task.isCancelled {
                let doneNow = finishedTasks.withLock { n -> Int in
                    defer { n = 0 }
                    return n
                }
                for _ in 0..<doneNow where unreaped > 0 {
                    _ = await group.next()
                    unreaped -= 1
                }
                let ev = await withCheckedContinuation { cont in
                    readQueue.async {
                        cont.resume(
                            returning: Self.readStdinChunk(fd: inputFD, maxBytes: 65_536, timeoutMs: self.pollTimeoutMs)
                        )
                    }
                }
                var chunk = Data()
                switch ev {
                case .idleTimeout: continue
                case .chunk(let d): chunk = d
                case .eof:
                    if discardingOversizedLine {
                        buffer.removeAll(keepingCapacity: false)
                    } else if buffer.count > maxLineBytes {
                        writeOversizedError()
                    } else if !buffer.isEmpty, let tail = String(data: buffer, encoding: .utf8) {
                        dispatchParsed(tail)
                    }
                case .failure(let err): StderrLog.write("stdin read error: \(err.localizedDescription)")
                }
                if chunk.isEmpty { break }
                var scanFrom = buffer.count
                if discardingOversizedLine {
                    guard let nl = chunk.firstIndex(of: 0x0A) else { continue }
                    discardingOversizedLine = false
                    let after = chunk.index(after: nl)
                    guard after < chunk.endIndex else { continue }
                    buffer.append(chunk[after...])
                } else {
                    buffer.append(chunk)
                }
                while let nl = buffer[buffer.index(buffer.startIndex, offsetBy: scanFrom)...].firstIndex(of: 0x0A) {
                    scanFrom = 0
                    if buffer.distance(from: buffer.startIndex, to: nl) > maxLineBytes {
                        buffer.removeSubrange(...nl)
                        writeOversizedError()
                        continue
                    }
                    let rawLine = String(decoding: buffer[..<nl], as: UTF8.self)
                    buffer.removeSubrange(...nl)
                    dispatchParsed(rawLine)
                }
                if buffer.count > maxLineBytes {
                    buffer.removeAll(keepingCapacity: false)
                    discardingOversizedLine = true
                    writeOversizedError()
                }
            }
            if Task.isCancelled { group.cancelAll() }
            await group.waitForAll()
        }
    }

    private static func readStdinChunk(fd: Int32, maxBytes: Int, timeoutMs: Int32) -> StdinReadEvent {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let rc = Darwin.poll(&pfd, 1, timeoutMs)
            if rc == 0 { return .idleTimeout }
            if rc < 0 {
                if errno == EINTR { continue }
                return .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
            }
            if (pfd.revents & Int16(POLLNVAL)) != 0 {
                return .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(EBADF)))
            }
            break
        }
        var buf = [UInt8](repeating: 0, count: maxBytes)
        while true {
            let n = Darwin.read(fd, &buf, maxBytes)
            if n > 0 { return .chunk(Data(buf.prefix(n))) }
            if n == 0 { return .eof }
            if errno != EINTR {
                return errno == EAGAIN ? .idleTimeout : .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
            }
        }
    }

    private func classifyAndHandleSync(_ rawLine: String) -> ParsedLineAction {
        let trimmed = rawLine.trimmed
        guard !trimmed.isEmpty else { return .ignore }
        guard let data = trimmed.data(using: .utf8), let req = try? JSONDecoder().decode(RPCRequest.self, from: data)
        else { return .immediate(rpcError(nil, RPCCode.parseError, "Invalid JSON-RPC request.")) }
        guard let id = req.id else { return .ignore }
        if let v = req.jsonrpc, v != "2.0" {
            return .immediate(rpcError(id, RPCCode.invalidRequest, "Unsupported jsonrpc version '\(v)'."))
        }
        switch req.method {
        case "initialize":
            let clientVer = req.params?["protocolVersion"]?.stringValue ?? "2024-11-05"
            let clientName = req.params?["clientInfo"]?.objectValue?["name"]?.stringValue
            let rawSid =
                (req.params?["clientInfo"]?.objectValue?["sessionId"]?.stringValue
                ?? req.params?["sessionId"]?.stringValue)?.trimmed
            let explicitSid = (rawSid?.isEmpty == false) ? rawSid : nil
            negotiatedClientIdentity.withLock {
                if $0 == nil {
                    $0 = DaemonClientIdentity.resolved(
                        environment: environmentProvider(), clientName: clientName,
                        fallbackSessionId: explicitSid ?? connectionFallbackSessionId,
                        fallbackIsSynthetic: explicitSid == nil)
                }
            }
            return .immediate(
                rpcResult(
                    id,
                    .object([
                        "protocolVersion": .string(clientVer), "capabilities": .object(["tools": .object([:])]),
                        "serverInfo": .object([
                            "name": .string(Self.serverName), "version": .string(Self.serverVersion),
                        ]),
                    ])))
        case "ping": return .immediate(rpcResult(id, .object([:])))
        case "tools/list":
            return .immediate(
                (try? JSONValue.fromEncodable(Tools.definitions)).map { rpcResult(id, .object(["tools": $0])) }
                    ?? rpcError(id, RPCCode.internalError, "Failed to serialize tools."))
        case "tools/call":
            guard let params = req.params, let name = params["name"]?.stringValue, !name.isEmpty else {
                return .immediate(rpcError(id, RPCCode.invalidParams, "Missing tool 'name' in params."))
            }
            return .toolCall(
                id: id, name: name, arguments: params["arguments"] ?? .object([:]), identity: currentClientIdentity)
        default: return .immediate(rpcError(id, RPCCode.methodNotFound, "Method not found: \(req.method)"))
        }
    }

    private func executeToolCall(id: RPCId, name: String, arguments: JSONValue, identity: DaemonClientIdentity) async
        -> String
    {
        let out = await client.withIdentity(identity).executeTool(name: name, arguments: arguments)
        return rpcResult(
            id,
            .object([
                "content": .array([
                    .object(["type": "text", "text": .string(out.payload.prettyPrintedJSONString())])
                ]), "isError": .bool(out.isError),
            ]))
    }

    public func handleLine(_ rawLine: String) async -> String? {
        switch classifyAndHandleSync(rawLine) {
        case .ignore: return nil
        case .immediate(let resp): return resp
        case .toolCall(let id, let name, let args, let identity):
            return await executeToolCall(id: id, name: name, arguments: args, identity: identity)
        }
    }

    private func rpcResult(_ id: RPCId, _ result: JSONValue) -> String {
        encodeResponse(RPCResponse(id: id, result: result))
    }

    private func rpcError(_ id: RPCId?, _ code: Int, _ msg: String) -> String {
        encodeResponse(RPCResponse(id: id, error: RPCErrorPayload(code: code, message: msg)))
    }

    private func encodeResponse(_ response: RPCResponse) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return (try? enc.encode(response)).map { String(decoding: $0, as: UTF8.self) }
            ?? #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Serialization error"}}"#
    }

    private func writeLine(_ line: String, to output: FileHandle) {
        if let data = (line + "\n").data(using: .utf8) {
            writeLock.withLock { _ in try? output.write(contentsOf: data) }
        }
    }
}
