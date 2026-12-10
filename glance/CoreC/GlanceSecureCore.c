//
//  GlanceSecureCore.c
//  glance
//

#define __STDC_WANT_LIB_EXT1__ 1

#include "GlanceSecureCore.h"

#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

// MARK: - Hardened Memory Operations

void glance_secure_zero(void * _Nullable ptr, size_t len) {
    if (ptr == NULL || len == 0) {
        return;
    }
    (void)memset_s(ptr, len, 0, len);
}

bool glance_mlock_buffer(const void * _Nullable ptr, size_t len) {
    if (ptr == NULL || len == 0) {
        return false;
    }
    return mlock(ptr, len) == 0;
}

void glance_munlock_buffer(const void * _Nullable ptr, size_t len) {
    if (ptr == NULL || len == 0) {
        return;
    }
    (void)munlock(ptr, len);
}

// MARK: - Instant Screen Lock

typedef void (*GlanceSACLockFn)(void);

static GlanceSACLockFn s_sac_lock_fn = NULL;

static void glance_resolve_sac_lock(void * _Nullable ctx) {
    (void)ctx;
    void *handle = dlopen(
        "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login",
        RTLD_LAZY | RTLD_LOCAL
    );
    if (handle == NULL) {
        return;
    }
    void *sym = dlsym(handle, "SACLockScreenImmediate");
    if (sym != NULL) {
        s_sac_lock_fn = (GlanceSACLockFn)sym;
    }
}

bool glance_lock_screen_immediate(void) {
    static dispatch_once_t once_token = 0;
    dispatch_once_f(&once_token, NULL, glance_resolve_sac_lock);
    if (s_sac_lock_fn != NULL) {
        s_sac_lock_fn();
        return true;
    }
    return false;
}

// MARK: - Event-Driven AXObserver Window Watcher

struct GlanceAXWatcher {
    pid_t pid;
    AXObserverRef _Nullable observer;
    AXUIElementRef _Nullable app_element;
    CFRunLoopSourceRef _Nullable run_loop_source;
    GlanceAXWindowEventCallback _Nullable callback;
    void * _Nullable context;
    bool active;
};

static void glance_ax_observer_trampoline(
    AXObserverRef observer,
    AXUIElementRef element,
    CFStringRef notification,
    void * _Nullable refcon
) {
    (void)observer;
    (void)element;
    (void)notification;
    GlanceAXWatcher *watcher = (GlanceAXWatcher *)refcon;
    if (watcher == NULL || !watcher->active || watcher->callback == NULL) {
        return;
    }
    watcher->callback(watcher->pid, watcher->context);
}

GlanceAXWatcher * _Nullable glance_ax_watcher_create(
    pid_t pid,
    GlanceAXWindowEventCallback _Nonnull callback,
    void * _Nullable context
) {
    if (pid <= 0 || callback == NULL) {
        return NULL;
    }

    GlanceAXWatcher *watcher = (GlanceAXWatcher *)calloc(1, sizeof(GlanceAXWatcher));
    if (watcher == NULL) {
        return NULL;
    }

    AXObserverRef observer = NULL;
    AXError createErr = AXObserverCreate(pid, glance_ax_observer_trampoline, &observer);
    if (createErr != kAXErrorSuccess || observer == NULL) {
        free(watcher);
        return NULL;
    }

    AXUIElementRef appElement = AXUIElementCreateApplication(pid);
    if (appElement == NULL) {
        CFRelease(observer);
        free(watcher);
        return NULL;
    }

    watcher->pid = pid;
    watcher->observer = observer;
    watcher->app_element = appElement;
    watcher->callback = callback;
    watcher->context = context;

    const CFStringRef notifications[3] = {
        kAXUIElementDestroyedNotification,
        kAXWindowMiniaturizedNotification,
        kAXApplicationHiddenNotification
    };

    int registeredCount = 0;
    for (int i = 0; i < 3; i++) {
        AXError addErr = AXObserverAddNotification(observer, appElement, notifications[i], watcher);
        if (addErr == kAXErrorSuccess || addErr == kAXErrorNotificationAlreadyRegistered) {
            registeredCount++;
        }
    }

    if (registeredCount == 0) {
        CFRelease(appElement);
        CFRelease(observer);
        free(watcher);
        return NULL;
    }

    CFRunLoopSourceRef source = AXObserverGetRunLoopSource(observer);
    if (source == NULL) {
        CFRelease(appElement);
        CFRelease(observer);
        free(watcher);
        return NULL;
    }

    watcher->run_loop_source = source;
    watcher->active = true;
    CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    return watcher;
}

void glance_ax_watcher_destroy(GlanceAXWatcher * _Nullable watcher) {
    if (watcher == NULL) {
        return;
    }

    watcher->active = false;
    watcher->callback = NULL;

    if (watcher->observer != NULL && watcher->app_element != NULL) {
        (void)AXObserverRemoveNotification(watcher->observer, watcher->app_element, kAXUIElementDestroyedNotification);
        (void)AXObserverRemoveNotification(watcher->observer, watcher->app_element, kAXWindowMiniaturizedNotification);
        (void)AXObserverRemoveNotification(watcher->observer, watcher->app_element, kAXApplicationHiddenNotification);
    }

    if (watcher->run_loop_source != NULL) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), watcher->run_loop_source, kCFRunLoopCommonModes);
        watcher->run_loop_source = NULL;
    }

    if (watcher->app_element != NULL) {
        CFRelease(watcher->app_element);
        watcher->app_element = NULL;
    }

    if (watcher->observer != NULL) {
        CFRelease(watcher->observer);
        watcher->observer = NULL;
    }

    free(watcher);
}
