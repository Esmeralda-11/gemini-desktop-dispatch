#ifndef GDD_CVIRTUAL_DISPLAY_BRIDGE_H
#define GDD_CVIRTUAL_DISPLAY_BRIDGE_H

#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque ARC-backed handle owning a dynamically resolved `CGVirtualDisplay` and its serial queue.
typedef struct GDDVirtualDisplayOpaque *GDDVirtualDisplayRef;

/// Returns `true` iff macOS runtime exposes `CGVirtualDisplay` and its companion classes/selectors.
bool gdd_vd_is_available(void);

/// Creates and activates a virtual display via runtime class lookup (zero private framework linkage).
GDDVirtualDisplayRef _Nullable gdd_vd_create(
    const char * _Nonnull name,
    uint32_t width,
    uint32_t height,
    double refreshRate,
    bool hiDPI,
    uint32_t productID,
    uint32_t vendorID,
    uint32_t serialNum,
    CGDirectDisplayID * _Nullable outDisplayID,
    const char * _Nullable * _Nullable outError
);

/// Returns `true` if the underlying `CGVirtualDisplay` reported termination via `terminationHandler`.
bool gdd_vd_is_terminated(GDDVirtualDisplayRef _Nullable handle);

/// Updates the active mode resolution/refresh-rate on an existing virtual display handle.
bool gdd_vd_reconfigure(
    GDDVirtualDisplayRef _Nonnull handle,
    uint32_t width,
    uint32_t height,
    double refreshRate,
    bool hiDPI,
    const char * _Nullable * _Nullable outError
);

/// Returns the `CGDirectDisplayID` associated with `handle`, or `kCGNullDirectDisplay` if null.
CGDirectDisplayID gdd_vd_display_id(GDDVirtualDisplayRef _Nullable handle);

/// Releases the virtual display handle safely (re-entrancy safe if invoked on its own serial queue).
void gdd_vd_destroy(GDDVirtualDisplayRef _Nullable handle);

#ifdef __cplusplus
}
#endif

#endif /* GDD_CVIRTUAL_DISPLAY_BRIDGE_H */
