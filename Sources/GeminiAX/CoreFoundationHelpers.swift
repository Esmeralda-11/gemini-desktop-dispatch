@preconcurrency import CoreFoundation
import Foundation

/// Zero-warning, non-crashing CoreFoundation type cast verified by runtime `CFGetTypeID`.
@inline(__always)
internal func cfSafeCast<T>(_ raw: CFTypeRef?, expectedTypeID: CFTypeID, as type: T.Type) -> T? {
    guard let ref = raw, CFGetTypeID(ref) == expectedTypeID else {
        return nil
    }
    return unsafeBitCast(ref, to: type)
}

extension StringProtocol {
    @inline(__always)
    internal var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    @inline(__always)
    internal var trimmedLower: String { trimmed.lowercased() }

    @inline(__always)
    internal var trimmedNonEmpty: String? {
        let value = trimmed
        return value.isEmpty ? nil : value
    }
}

@inline(__always)
internal func sleepMs(_ ms: UInt64) async {
    if ms > 0 { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
}

@inline(__always)
internal func sleepMsThrowing(_ ms: UInt64) async throws {
    if ms > 0 { try await Task.sleep(nanoseconds: ms * 1_000_000) }
}


