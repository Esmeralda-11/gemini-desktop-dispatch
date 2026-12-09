import Darwin
import Foundation
import os

public enum JSONValue: Codable, Sendable, Equatable {
    case null, bool(Bool), int(Int), double(Double), string(String), array([JSONValue]), object([String: JSONValue])
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else if let o = try? c.decode([String: JSONValue].self) { self = .object(o) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value") }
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
}

public enum RPCId: Codable, Sendable, Equatable {
    case int(Int), string(String)
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "RPC id must be int or string") }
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
    public var jsonrpc: String?, id: RPCId?, method: String, params: JSONValue?
    public init(jsonrpc: String? = "2.0", id: RPCId? = nil, method: String, params: JSONValue? = nil) { (self.jsonrpc, self.id, self.method, self.params) = (jsonrpc, id, method, params) }
}
public struct RPCErrorPayload: Codable, Sendable, Equatable {
    public var code: Int, message: String, data: JSONValue?
    public init(code: Int, message: String, data: JSONValue? = nil) { (self.code, self.message, self.data) = (code, message, data) }
}
public struct RPCResponse: Codable, Sendable, Equatable {
    public var jsonrpc: String = "2.0", id: RPCId?, result: JSONValue?, error: RPCErrorPayload?
    public init(id: RPCId?, result: JSONValue) { (self.id, self.result, self.error) = (id, result, nil) }
    public init(id: RPCId?, error: RPCErrorPayload) { (self.id, self.result, self.error) = (id, nil, error) }
}
public enum RPCCode { public static let parseError = -32700, invalidRequest = -32600, methodNotFound = -32601, invalidParams = -32602, internalError = -32603 }
public enum StderrLog {
    public static func write(_ message: String) { if let data = "[gdd] \(Security.scrubSecrets(message))\n".data(using: .utf8) { FileHandle.standardError.write(data) } }
}

public final class MCPServer: @unchecked Sendable {
    public static let serverName = "gemini-desktop-dispatch", serverVersion = Tools.version
    internal enum StdinReadEvent: Sendable { case chunk(Data), eof, idleTimeout, failure(NSError) }
    private let client: DaemonClient, environmentProvider: @Sendable () -> [String: String], pollTimeoutMs: Int32
    private let writeLock = OSAllocatedUnfairLock<Void>(initialState: ()), connectionFallbackSessionId: String, negotiatedClientIdentity: OSAllocatedUnfairLock<DaemonClientIdentity?>

    public init(client: DaemonClient = DaemonClient(), environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }, pollTimeoutMs: Int32 = 500, sessionIdentity: DaemonClientIdentity? = nil) {
        (self.client, self.environmentProvider, self.pollTimeoutMs) = (client, environmentProvider, max(10, pollTimeoutMs))
        self.connectionFallbackSessionId = "mcp-\(Darwin.getpid())-\(UUID().uuidString.prefix(8).lowercased())"
        self.negotiatedClientIdentity = OSAllocatedUnfairLock(initialState: sessionIdentity)
    }
    public convenience init(engine: GDDEngine, environmentProvider: (@Sendable () -> [String: String])? = nil, pollTimeoutMs: Int32 = 500, sessionIdentity: DaemonClientIdentity? = nil) {
        self.init(client: .inMemory(engine: engine), environmentProvider: environmentProvider ?? engine.executor.environmentProvider, pollTimeoutMs: pollTimeoutMs, sessionIdentity: sessionIdentity)
    }
    public convenience init(executor: ToolExecutor, pollTimeoutMs: Int32 = 500, sessionIdentity: DaemonClientIdentity? = nil) {
        self.init(engine: GDDEngine(executor: executor), environmentProvider: executor.environmentProvider, pollTimeoutMs: pollTimeoutMs, sessionIdentity: sessionIdentity)
    }
    public var currentClientIdentity: DaemonClientIdentity {
        negotiatedClientIdentity.withLock({ $0 }) ?? DaemonClientIdentity.resolved(environment: environmentProvider(), fallbackSessionId: connectionFallbackSessionId, fallbackIsSynthetic: true)
    }

    public func run(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) async {
        Darwin.signal(SIGPIPE, SIG_IGN)
        var buffer = Data()
        let maxLineBytes = 32 * 1024 * 1024, inputFD = input.fileDescriptor, readQueue = DispatchQueue(label: "gdd.mcp.stdin")
        await withTaskGroup(of: Void.self) { group in
            while true {
                let ev = await withCheckedContinuation { cont in readQueue.async { cont.resume(returning: Self.readStdinChunk(fd: inputFD, maxBytes: 65_536, timeoutMs: self.pollTimeoutMs)) } }
                var chunk = Data()
                switch ev {
                case .idleTimeout: continue
                case .chunk(let d): chunk = d
                case .eof: if !buffer.isEmpty, let tail = String(data: buffer, encoding: .utf8) { group.addTask { [self] in if let line = await self.handleLine(tail) { self.writeLine(line, to: output) } } }
                case .failure(let err): StderrLog.write("stdin read error: \(err.localizedDescription)")
                }
                if chunk.isEmpty { break }
                buffer.append(chunk)
                if buffer.count > maxLineBytes && buffer.firstIndex(of: 0x0A) == nil {
                    buffer.removeAll(keepingCapacity: false)
                    writeLine(rpcError(nil, RPCCode.invalidRequest, "Request line exceeds 32MB limit."), to: output)
                    continue
                }
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let rawLine = String(decoding: buffer[..<nl], as: UTF8.self)
                    buffer.removeSubrange(...nl)
                    group.addTask { [self] in if let line = await self.handleLine(rawLine) { self.writeLine(line, to: output) } }
                }
            }
            await group.waitForAll()
        }
    }

    private static func readStdinChunk(fd: Int32, maxBytes: Int, timeoutMs: Int32) -> StdinReadEvent {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let rc = Darwin.poll(&pfd, 1, timeoutMs)
            if rc == 0 { return .idleTimeout }
            if rc < 0 { if errno == EINTR { continue } else { return .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(errno))) } }
            if (pfd.revents & Int16(POLLNVAL)) != 0 { return .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(EBADF))) }
            break
        }
        var buf = [UInt8](repeating: 0, count: maxBytes)
        while true {
            let n = Darwin.read(fd, &buf, maxBytes)
            if n > 0 { return .chunk(Data(buf.prefix(n))) }
            if n == 0 { return .eof }
            if errno != EINTR { return errno == EAGAIN ? .idleTimeout : .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(errno))) }
        }
    }

    public func handleLine(_ rawLine: String) async -> String? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8), let req = try? JSONDecoder().decode(RPCRequest.self, from: data) else { return rpcError(nil, RPCCode.parseError, "Invalid JSON-RPC request.") }
        guard let id = req.id else { return nil }
        if let v = req.jsonrpc, v != "2.0" { return rpcError(id, RPCCode.invalidRequest, "Unsupported jsonrpc version '\(v)'.") }
        switch req.method {
        case "initialize":
            let clientVer = req.params?["protocolVersion"]?.stringValue ?? "2024-11-05", clientName = req.params?["clientInfo"]?.objectValue?["name"]?.stringValue
            let rawSid = (req.params?["clientInfo"]?.objectValue?["sessionId"]?.stringValue ?? req.params?["sessionId"]?.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines), explicitSid = (rawSid?.isEmpty == false) ? rawSid : nil
            negotiatedClientIdentity.withLock { if $0 == nil { $0 = DaemonClientIdentity.resolved(environment: environmentProvider(), clientName: clientName, fallbackSessionId: explicitSid ?? connectionFallbackSessionId, fallbackIsSynthetic: explicitSid == nil) } }
            return rpcResult(id, .object(["protocolVersion": .string(clientVer), "capabilities": .object(["tools": .object([:])]), "serverInfo": .object(["name": .string(Self.serverName), "version": .string(Self.serverVersion)])]))
        case "ping": return rpcResult(id, .object([:]))
        case "tools/list": return (try? JSONValue.fromEncodable(Tools.definitions)).map { rpcResult(id, .object(["tools": $0])) } ?? rpcError(id, RPCCode.internalError, "Failed to serialize tools.")
        case "tools/call":
            guard let params = req.params, let name = params["name"]?.stringValue, !name.isEmpty else { return rpcError(id, RPCCode.invalidParams, "Missing tool 'name' in params.") }
            let out = await client.withIdentity(currentClientIdentity).executeTool(name: name, arguments: params["arguments"] ?? .object([:]))
            return rpcResult(id, .object(["content": .array([.object(["type": .string("text"), "text": .string(out.payload.prettyPrintedJSONString())])]), "isError": .bool(out.isError)]))
        default: return rpcError(id, RPCCode.methodNotFound, "Method not found: \(req.method)")
        }
    }
    private func rpcResult(_ id: RPCId, _ result: JSONValue) -> String { encodeResponse(RPCResponse(id: id, result: result)) }
    private func rpcError(_ id: RPCId?, _ code: Int, _ msg: String) -> String { encodeResponse(RPCResponse(id: id, error: RPCErrorPayload(code: code, message: msg))) }
    private func encodeResponse(_ response: RPCResponse) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return (try? enc.encode(response)).map { String(decoding: $0, as: UTF8.self) } ?? #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Serialization error"}}"#
    }
    private func writeLine(_ line: String, to output: FileHandle) { if let data = (line + "\n").data(using: .utf8) { writeLock.withLock { _ in try? output.write(contentsOf: data) } } }
}
