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

/// Optional C callback invoked if WindowServer terminates an active `CGVirtualDisplay` instance.
typedef void (*GDDVirtualDisplayTerminationCallback)(
    CGDirectDisplayID displayID,
    void * _Nullable context
);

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

/// Registers or clears a termination observer on an existing virtual display handle.
void gdd_vd_set_termination_handler(
    GDDVirtualDisplayRef _Nullable handle,
    GDDVirtualDisplayTerminationCallback _Nullable callback,
    void * _Nullable context
);

/// Returns `true` if the underlying `CGVirtualDisplay` reported termination via `terminationHandler`.
bool gdd_vd_is_terminated(GDDVirtualDisplayRef _Nullable handle);

/// Returns the configured maximum pixel width declared on the descriptor for `handle` (0 if null).
uint32_t gdd_vd_max_pixels_wide(GDDVirtualDisplayRef _Nullable handle);

/// Returns the configured maximum pixel height declared on the descriptor for `handle` (0 if null).
uint32_t gdd_vd_max_pixels_high(GDDVirtualDisplayRef _Nullable handle);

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
