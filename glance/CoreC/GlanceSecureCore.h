//
//  GlanceSecureCore.h
//  glance
//
//  Hardened C11 security & low-level macOS system primitives:
//  - Guaranteed compiler-barrier memory zeroing (`memset_s`) and page locking (`mlock`/`munlock`)
//    for decrypted credential buffers.
//  - Cached private `SACLockScreenImmediate` dynamic symbol lookup for instant screen lock.
//  - Event-driven native `AXObserver` window-close watcher for instant App Lock relock.
//

#ifndef GLANCE_SECURE_CORE_H
#define GLANCE_SECURE_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Securely overwrites `len` bytes at `ptr` with zeroes using C11 `memset_s`.
/// Unlike Swift `Data.resetBytes` or `memset`, the compiler cannot optimize this away.
void glance_secure_zero(void * _Nullable ptr, size_t len);

/// Pins `len` bytes at `ptr` in physical RAM (`mlock`) so macOS never pages the buffer to swap.
/// Returns true if the kernel pinned the memory pages.
bool glance_mlock_buffer(const void * _Nullable ptr, size_t len);

/// Unpins previously locked memory pages (`munlock`). Always call after `glance_secure_zero`.
void glance_munlock_buffer(const void * _Nullable ptr, size_t len);

/// Immediately locks the macOS login session via the cached `SACLockScreenImmediate` symbol.
/// Returns true if invoked, or false if the private symbol is unavailable on this OS.
bool glance_lock_screen_immediate(void);

/// Opaque handle for an event-driven Accessibility (`AXObserver`) watcher attached to one app PID.
typedef struct GlanceAXWatcher GlanceAXWatcher;

/// Invoked on the main run loop whenever a watched app destroys, miniaturizes, or hides a window.
typedef void (*GlanceAXWindowEventCallback)(pid_t pid, void * _Nullable context);

/// Attaches a native `AXObserver` to `pid` on the main CFRunLoop.
/// Returns NULL if Accessibility is not granted or the process cannot be observed.
GlanceAXWatcher * _Nullable glance_ax_watcher_create(
    pid_t pid,
    GlanceAXWindowEventCallback _Nonnull callback,
    void * _Nullable context
);

/// Detaches the `AXObserver` from the main CFRunLoop and frees all associated resources.
void glance_ax_watcher_destroy(GlanceAXWatcher * _Nullable watcher);

#ifdef __cplusplus
}
#endif

#endif /* GLANCE_SECURE_CORE_H */
