import Darwin
import Foundation

/// Newline-delimited JSON-RPC 2.0 MCP server over stdio pipes (RAM-only, logs to stderr).
public final class MCPServer: @unchecked Sendable {
    public static let serverName = "gemini-desktop-dispatch"
    public static let serverVersion = "4.1.0"

    private let executor: ToolExecutor
    private let writeLock = NSLock()

    public init(executor: ToolExecutor) {
        self.executor = executor
    }

    /// Runs the stdio loop until EOF on `input`, flushing each response immediately.
    public func run(
        input: FileHandle = .standardInput,
        output: FileHandle = .standardOutput
    ) async {
        // Ignore SIGPIPE so a closed client pipe never kills the process unexpectedly.
        Darwin.signal(SIGPIPE, SIG_IGN)
        StderrLog.write("MCP server \(Self.serverVersion) started on stdio.")

        var buffer = Data()
        let chunkSize = 64 * 1024
        let maxLineBytes = 32 * 1024 * 1024
        let inputFD = input.fileDescriptor
        let readQueue = DispatchQueue(label: "gdd.mcp.stdin")

        await withTaskGroup(of: Void.self) { group in
            while true {
                let readResult = await readAvailableChunk(fd: inputFD, maxBytes: chunkSize, queue: readQueue)
                guard case .success(let chunk) = readResult else {
                    if case .failure(let err) = readResult {
                        StderrLog.write("stdin read error: \(err.localizedDescription)")
                    }
                    break
                }

                if chunk.isEmpty {
                    // EOF reached: process any remaining buffered line, then drain in-flight tasks cleanly.
                    if !buffer.isEmpty, let trailing = String(data: buffer, encoding: .utf8) {
                        group.addTask { [self] in
                            if let responseLine = await self.handleLine(trailing) {
                                self.writeLine(responseLine, to: output)
                            }
                        }
                    }
                    break
                }

                buffer.append(chunk)
                if buffer.count > maxLineBytes && buffer.firstIndex(of: 0x0A) == nil {
                    StderrLog.write("stdin line exceeded \(maxLineBytes) bytes; resetting buffer.")
                    buffer.removeAll(keepingCapacity: false)
                    writeLine(
                        encodeResponse(
                            RPCResponse(
                                id: nil,
                                error: RPCErrorPayload(code: RPCCode.invalidRequest, message: "Request line exceeds 32MB limit.")
                            )
                        ),
                        to: output
                    )
                    continue
                }
                while let newlineIdx = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[..<newlineIdx]
                    buffer.removeSubrange(...newlineIdx)
                    let rawLine = String(decoding: lineData, as: UTF8.self)
                    // Dispatch concurrently so long-running `dispatch`/`continue` waits never block `ping` or `inspect`.
                    group.addTask { [self] in
                        if let responseLine = await self.handleLine(rawLine) {
                            self.writeLine(responseLine, to: output)
                        }
                    }
                }
            }
            await group.waitForAll()
        }

        StderrLog.write("MCP server exiting cleanly on EOF.")
    }

    private func readAvailableChunk(
        fd: Int32,
        maxBytes: Int,
        queue: DispatchQueue
    ) async -> Result<Data, NSError> {
        await withCheckedContinuation { continuation in
            queue.async {
                var buf = [UInt8](repeating: 0, count: maxBytes)
                while true {
                    let n = Darwin.read(fd, &buf, maxBytes)
                    if n > 0 {
                        continuation.resume(returning: .success(Data(buf.prefix(n))))
                        return
                    }
                    if n == 0 {
                        continuation.resume(returning: .success(Data()))
                        return
                    }
                    if errno == EINTR {
                        continue
                    }
                    let err = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    continuation.resume(returning: .failure(err))
                    return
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
        do {
            request = try JSONDecoder().decode(RPCRequest.self, from: data)
        } catch {
            return encodeResponse(
                RPCResponse(
                    id: nil,
                    error: RPCErrorPayload(code: RPCCode.parseError, message: "Parse error: \(error.localizedDescription)")
                )
            )
        }

        // JSON-RPC notifications have no `id` and must not emit a response.
        guard let id = request.id else {
            return nil
        }

        if let version = request.jsonrpc, version != "2.0" {
            return encodeResponse(
                RPCResponse(id: id, error: RPCErrorPayload(code: RPCCode.invalidRequest, message: "Unsupported jsonrpc version '\(version)'."))
            )
        }

        switch request.method {
        case "initialize":
            let clientVersion = request.params?["protocolVersion"]?.stringValue ?? "2024-11-05"
            let result: JSONValue = .object([
                "protocolVersion": .string(clientVersion),
                "capabilities": .object([
                    "tools": .object([:]),
                ]),
                "serverInfo": .object([
                    "name": .string(Self.serverName),
                    "version": .string(Self.serverVersion),
                ]),
            ])
            return encodeResponse(RPCResponse(id: id, result: result))

        case "ping":
            return encodeResponse(RPCResponse(id: id, result: .object([:])))

        case "tools/list":
            do {
                let toolsJSON = try JSONValue.fromEncodable(Tools.definitions)
                return encodeResponse(RPCResponse(id: id, result: .object(["tools": toolsJSON])))
            } catch {
                return encodeResponse(
                    RPCResponse(id: id, error: RPCErrorPayload(code: RPCCode.internalError, message: "Failed to serialize tools."))
                )
            }

        case "tools/call":
            guard let params = request.params,
                  let toolName = params["name"]?.stringValue,
                  !toolName.isEmpty else {
                return encodeResponse(
                    RPCResponse(id: id, error: RPCErrorPayload(code: RPCCode.invalidParams, message: "Missing tool 'name' in params."))
                )
            }
            let args = params["arguments"] ?? .object([:])
            let outcome = await executor.execute(name: toolName, arguments: args)
            let resultObj: JSONValue = .object([
                "content": .array([
                    .object([
                        "type": .string("text"),
                        "text": .string(outcome.payload.prettyPrintedJSONString()),
                    ]),
                ]),
                "isError": .bool(outcome.isError),
            ])
            return encodeResponse(RPCResponse(id: id, result: resultObj))

        default:
            return encodeResponse(
                RPCResponse(id: id, error: RPCErrorPayload(code: RPCCode.methodNotFound, message: "Method not found: \(request.method)"))
            )
        }
    }

    private func encodeResponse(_ response: RPCResponse) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(response) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Serialization error"}}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func writeLine(_ line: String, to output: FileHandle) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        // Serialize concurrent JSON-RPC responses so output lines never interleave.
        writeLock.lock()
        defer { writeLock.unlock() }
        try? output.write(contentsOf: data)
    }
}
