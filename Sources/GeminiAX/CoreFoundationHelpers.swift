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
