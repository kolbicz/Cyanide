//
//  switcher_autoclose.m
//  Cyanide
//
//  See switcher_autoclose.h.
//
//  How it works, with no code of ours in SpringBoard:
//  for each listed app, an NSInvocation is built in SpringBoard that does
//
//      [switcher performSelectorOnMainThread:@selector(_deleteAppLayoutsMatchingBundleIdentifier:)
//                                 withObject:@"<bundle ID>"
//                              waitUntilDone:NO];
//
//  (switcher = SBMainSwitcherControllerCoordinator, the same call the
//  location shortcut uses to remove Cyanide's own card), and it is
//  registered with NSNotificationCenter as the observer of
//  SBApplicationDidExitNotification for that app's SBApplication, with
//  -invoke as the selector. -invoke ignores the notification argument.
//
//  SBApplicationDidExitNotification was found with a recording observer on
//  iOS 18.5 (22F76): an app that opens another app and quits gets
//  ProcessStateDidChange (launch, background), two button-registration
//  notifications, ProcessStateDidChange, then DidExit last. Only DidExit
//  means the process is gone, so a running app is never closed.
//
//  SpringBoard keeps one SBApplication per app for its whole life, so the
//  observer covers every later launch. The invocation is retained by us
//  (NSNotificationCenter doesn't retain observers) and released on stop;
//  a respring discards all of it.
//

#import "switcher_autoclose.h"
#import "remote_objc.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <stdio.h>
#import <string.h>
#import <sys/sysctl.h>
#import <sys/time.h>

#define AC_EXIT_NOTIFICATION "SBApplicationDidExitNotification"

// Saved across Cyanide launches; only valid for the same SpringBoard (pid)
// in the same boot, since the pointers live in that process. The boot is
// identified by kern.bootsessionuuid: kern.boottime moves when the clock is
// stepped, which made the state look stale and left observers unremovable.
static NSString *const kACStateKey = @"CyanideSwitcherAutoCloseObservers";

// The switcher's owner and its delete-by-bundle selector, newest first
// (same lookup as app_switcher.m).
static const char *const kACSwitcherClasses[] = {
    "SBMainSwitcherControllerCoordinator",
    "SBMainSwitcherViewController",
};
static const char *const kACDeleteSelectors[] = {
    "_deleteAppLayoutsMatchingBundleIdentifier:",
    "deleteAppLayoutsMatchingBundleIdentifier:",
};

static uint64_t ac_boot_time(void)
{
    struct timeval bootTime = {0};
    size_t size = sizeof(bootTime);
    if (sysctlbyname("kern.boottime", &bootTime, &size, NULL, 0) != 0) return 0;
    return (uint64_t)bootTime.tv_sec;
}

static NSString *ac_boot_session(void)
{
    char buf[64] = {0};
    size_t size = sizeof(buf) - 1;
    if (sysctlbyname("kern.bootsessionuuid", buf, &size, NULL, 0) != 0 || buf[0] == 0) return nil;
    return [NSString stringWithUTF8String:buf];
}

// Same boot as when `saved` was written. Prefers the boot session UUID;
// state from older builds only has the boot time, compared with slack.
static bool ac_same_boot(NSDictionary *saved)
{
    NSString *stored = saved[@"session"];
    NSString *current = ac_boot_session();
    if ([stored isKindOfClass:NSString.class] && stored.length && current.length) {
        return [stored isEqualToString:current];
    }
    uint64_t storedBoot = [saved[@"boot"] unsignedLongLongValue];
    uint64_t currentBoot = ac_boot_time();
    if (storedBoot == 0 || currentBoot == 0) return storedBoot == currentBoot;
    uint64_t delta = storedBoot > currentBoot ? storedBoot - currentBoot : currentBoot - storedBoot;
    return delta <= 120;   // clock steps are seconds; reboots are far apart
}

static uint64_t ac_springboard_pid(void)
{
    return r_dlsym_call(R_TIMEOUT, "getpid", 0, 0, 0, 0, 0, 0, 0, 0);
}

static uint64_t ac_center(void)
{
    uint64_t cls = r_class("NSNotificationCenter");
    return r_is_objc_ptr(cls) ? r_msg2(cls, "defaultCenter", 0, 0, 0, 0) : 0;
}

static uint64_t ac_application(const char *bundleID)
{
    uint64_t ctrl = r_msg2(r_class("SBApplicationController"), "sharedInstance", 0, 0, 0, 0);
    if (!r_is_objc_ptr(ctrl) || !r_responds(ctrl, "applicationWithBundleIdentifier:")) return 0;
    uint64_t bid = r_nsstr_retained(bundleID);
    if (!r_is_objc_ptr(bid)) return 0;
    uint64_t app = r_msg2(ctrl, "applicationWithBundleIdentifier:", bid, 0, 0, 0);
    r_release(bid);
    return r_is_objc_ptr(app) ? app : 0;
}

static uint64_t ac_switcher(const char **deleteSelOut)
{
    for (size_t c = 0; c < sizeof(kACSwitcherClasses) / sizeof(kACSwitcherClasses[0]); c++) {
        uint64_t cls = r_class(kACSwitcherClasses[c]);
        if (!r_is_objc_ptr(cls) || !r_responds(cls, "sharedInstance")) continue;
        uint64_t inst = r_msg2_main(cls, "sharedInstance", 0, 0, 0, 0);
        if (!r_is_objc_ptr(inst)) continue;
        for (size_t s = 0; s < sizeof(kACDeleteSelectors) / sizeof(kACDeleteSelectors[0]); s++) {
            if (r_responds(inst, kACDeleteSelectors[s])) {
                *deleteSelOut = kACDeleteSelectors[s];
                printf("[AUTOCLOSE] using -[%s %s]\n", kACSwitcherClasses[c], kACDeleteSelectors[s]);
                return inst;
            }
        }
    }
    return 0;
}

// Copies `size` bytes into SpringBoard and sets them as argument `index`.
static bool ac_set_argument(uint64_t inv, const void *value, size_t size, uint64_t index)
{
    uint64_t mem = r_dlsym_call(R_TIMEOUT, "calloc", 1, 8, 0, 0, 0, 0, 0, 0);
    if (!mem) return false;
    bool ok = remote_write(mem, value, size);
    if (ok) {
        r_msg2(inv, "setArgument:atIndex:", mem, index, 0, 0);
        ok = r_last_call_ok();
    }
    r_free(mem);   // NSInvocation copies the bytes
    return ok;
}

// A retained invocation of
// [switcher performSelectorOnMainThread:deleteSel withObject:bundleID waitUntilDone:NO].
static uint64_t ac_make_invocation(uint64_t switcher, const char *deleteSel, const char *bundleID)
{
    uint64_t pomt = r_sel("performSelectorOnMainThread:withObject:waitUntilDone:");
    uint64_t del = r_sel(deleteSel);
    uint64_t sig = pomt ? r_msg2(switcher, "methodSignatureForSelector:", pomt, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(sig) || !del) return 0;
    uint64_t inv = r_msg2(r_class("NSInvocation"), "invocationWithMethodSignature:", sig, 0, 0, 0);
    if (!r_is_objc_ptr(inv)) return 0;
    r_msg2(inv, "retain", 0, 0, 0, 0);   // ours until stop; the center won't retain it
    if (!r_last_call_ok()) return 0;

    uint64_t bid = r_nsstr_retained(bundleID);
    uint8_t wait = 0;
    bool ok = r_is_objc_ptr(bid);
    if (ok) { r_msg2(inv, "setTarget:", switcher, 0, 0, 0); ok = r_last_call_ok(); }
    if (ok) { r_msg2(inv, "setSelector:", pomt, 0, 0, 0); ok = r_last_call_ok(); }
    ok = ok && ac_set_argument(inv, &del, sizeof(del), 2);
    ok = ok && ac_set_argument(inv, &bid, sizeof(bid), 3);
    ok = ok && ac_set_argument(inv, &wait, sizeof(wait), 4);
    // Keeps the target and the bundle ID string alive with the invocation.
    if (ok) { r_msg2(inv, "retainArguments", 0, 0, 0, 0); ok = r_last_call_ok(); }
    if (r_is_objc_ptr(bid)) r_release(bid);
    if (!ok) {
        r_release(inv);
        return 0;
    }
    return inv;
}

static NSDictionary *ac_saved_state(uint64_t pid)
{
    NSDictionary *saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:kACStateKey];
    if (!saved) return nil;
    if (!ac_same_boot(saved) || [saved[@"pid"] unsignedLongLongValue] != pid) {
        // Another SpringBoard: its observers died with it.
        [NSUserDefaults.standardUserDefaults removeObjectForKey:kACStateKey];
        return nil;
    }
    return saved;
}

// Unregisters (on SpringBoard's main thread, where the exit is posted) and
// releases every observer this SpringBoard got from an earlier apply.
static int ac_remove_saved(uint64_t pid)
{
    NSDictionary *saved = ac_saved_state(pid);
    if (!saved) return 0;
    uint64_t center = ac_center();
    NSDictionary<NSString *, NSNumber *> *observers = saved[@"observers"];
    int removed = 0;
    for (NSString *bundleID in observers) {
        uint64_t inv = observers[bundleID].unsignedLongLongValue;
        if (!r_is_objc_ptr(inv)) continue;
        if (r_is_objc_ptr(center)) r_msg2_main(center, "removeObserver:", inv, 0, 0, 0);
        r_release(inv);
        removed++;
    }
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kACStateKey];
    return removed;
}

// The probe build (test only) left a recording NSMutableArray observing the
// app in this SpringBoard: unregister and release it.
static void ac_remove_probe_leftover(uint64_t pid)
{
    NSString *const key = @"CyanideSwitcherAutoCloseProbe";
    NSDictionary *probe = [NSUserDefaults.standardUserDefaults dictionaryForKey:key];
    if (!probe) return;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
    if (!ac_same_boot(probe) || [probe[@"pid"] unsignedLongLongValue] != pid) return;
    uint64_t center = ac_center();
    NSDictionary<NSString *, NSNumber *> *arrays = probe[@"arrays"];
    for (NSString *bundleID in arrays) {
        uint64_t array = arrays[bundleID].unsignedLongLongValue;
        if (!r_is_objc_ptr(array)) continue;
        if (r_is_objc_ptr(center)) r_msg2_main(center, "removeObserver:", array, 0, 0, 0);
        r_release(array);
    }
    printf("[AUTOCLOSE] removed the probe recorder\n");
}

bool autoclose_apply_in_session(NSArray<NSString *> *bundleIDs)
{
    uint64_t pid = ac_springboard_pid();
    if (!pid) {
        printf("[AUTOCLOSE] SpringBoard pid unavailable\n");
        return false;
    }
    ac_remove_probe_leftover(pid);
    // Re-applying replaces the earlier observers, so the list can change.
    ac_remove_saved(pid);

    if (bundleIDs.count == 0) {
        log_user("[AUTOCLOSE] No apps listed. Add bundle IDs in the tweak's settings.\n");
        return false;
    }
    const char *deleteSel = NULL;
    uint64_t switcher = ac_switcher(&deleteSel);
    uint64_t center = ac_center();
    uint64_t name = r_nsstr_retained(AC_EXIT_NOTIFICATION);
    uint64_t invoke = r_sel("invoke");
    if (!switcher || !r_is_objc_ptr(center) || !r_is_objc_ptr(name) || !invoke) {
        log_user("[AUTOCLOSE] The App Switcher or the notification center isn't available on this iOS build. Nothing changed.\n");
        if (r_is_objc_ptr(name)) r_release(name);
        return false;
    }

    NSMutableDictionary<NSString *, NSNumber *> *observers = [NSMutableDictionary dictionary];
    for (NSString *bundleID in bundleIDs) {
        uint64_t app = ac_application(bundleID.UTF8String);
        if (!app) {
            log_user("[AUTOCLOSE] %s is not installed; skipped.\n", bundleID.UTF8String);
            continue;
        }
        uint64_t inv = ac_make_invocation(switcher, deleteSel, bundleID.UTF8String);
        if (!inv) {
            log_user("[AUTOCLOSE] %s: could not prepare the card removal; skipped.\n", bundleID.UTF8String);
            continue;
        }
        r_msg2_main(center, "addObserver:selector:name:object:", inv, invoke, name, app);
        if (!r_last_main_ok()) {
            printf("[AUTOCLOSE] addObserver for %s not confirmed\n", bundleID.UTF8String);
        }
        observers[bundleID] = @(inv);
        log_user("[AUTOCLOSE] %s: its switcher card is removed whenever it quits.\n", bundleID.UTF8String);
    }
    r_release(name);
    if (observers.count == 0) return false;
    NSMutableDictionary *state = [NSMutableDictionary dictionary];
    state[@"boot"] = @(ac_boot_time());
    state[@"session"] = ac_boot_session();   // nil-safe: key omitted if unavailable
    state[@"pid"] = @(pid);
    state[@"observers"] = observers;
    [NSUserDefaults.standardUserDefaults setObject:state forKey:kACStateKey];
    return true;
}

bool autoclose_stop_in_session(void)
{
    uint64_t pid = ac_springboard_pid();
    if (pid) ac_remove_probe_leftover(pid);
    int removed = pid ? ac_remove_saved(pid) : 0;
    if (removed) log_user("[AUTOCLOSE] Switcher cards are kept again (%d app(s)).\n", removed);
    return true;
}

void autoclose_forget_remote_state(void)
{
    // Nothing is cached in Cyanide; the saved state checks pid and boot.
}
