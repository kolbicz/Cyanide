//
//  notif_probe.m
//  Cyanide
//
//  See notif_probe.h. Read-only: every selector is checked with
//  respondsToSelector: before it is sent, and only getters are sent.
//

#import "notif_probe.h"
#import "locked_previews.h"
#import "remote_objc.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <stdio.h>
#import <string.h>
#import <stdlib.h>
#import <unistd.h>

// Section IDs that can belong to Shortcuts / its automations.
#define NP_SECTION_PREDICATE \
    "SELF CONTAINS[c] 'shortcut' OR SELF CONTAINS[c] 'workflow' OR SELF CONTAINS[c] 'automation'"
#define NP_MAX_SECTIONS 8
#define NP_MAX_SUBSECTIONS 8
#define NP_MAX_LIST_CHARS 40000
#define NP_MAX_IVARS 96
#define NP_PAGE_SIZE 0x4000
#define NP_WATCH_MAX_ITEMS 3000     // larger collections are not diffed
#define NP_WATCH_MAX_LINES 12       // per part and sample

typedef struct {
    char name[96];
    char type[96];
    uint64_t offset;
} NPIvar;

typedef struct {
    const char *selector;
    bool isBool;
} NPField;

// BBSectionInfo getters that decide whether and how a notification shows.
// Missing ones are reported as such.
static const NPField kNPFields[] = {
    { "allowsNotifications",          true  },
    { "alertType",                    false },   // 0 none, 1 banner, 2 alert
    { "pushSettings",                 false },
    { "showsInNotificationCenter",    true  },
    { "showsInLockScreen",            true  },
    { "showsOnExternalDevices",       true  },
    { "lockScreenSetting",            false },
    { "notificationCenterSetting",    false },
    { "alertStyle",                   false },
    { "contentPreviewSetting",        false },
    { "timeSensitiveSetting",         false },
    { "scheduledDeliverySetting",     false },
    { "announceSetting",              false },
    { "carPlaySetting",               false },
    { "criticalAlertSetting",         false },
    { "authorizationStatus",          false },
    { "suppressFromSettings",         true  },
    { "sectionType",                  false },
    { "sectionCategory",              false },
    { "bulletinGroupingSetting",      false },
};

// Server and class entry points a later write would use; only checked.
static const char *const kNPServerSelectors[] = {
    "_setSectionInfo:forSectionID:",
    "setSectionInfo:forSectionID:",
    "_setSectionInfoNoteSettingsChanged:forSectionID:",
    "_sectionInfoForSectionID:effective:",
    "_updateSectionInfoForSectionID:handler:",
    "_writeSectionInfo",
    "_saveSectionInfo",
};
static const char *const kNPClassSelectors[] = {
    "savedSectionInfo",
    "writeSavedSectionInfo:",
};

static void np_line(NSMutableString *report, NSString *line)
{
    [report appendString:line];
    [report appendString:@"\n"];
    log_user("[NOTIFPROBE] %s\n", line.UTF8String);
}

// A remote NSString of up to maxChars characters (longer ones are cut
// first: getCString:maxLength: fails on strings that don't fit).
static NSString *np_string(uint64_t str, size_t maxChars)
{
    if (!r_is_objc_ptr(str) || !r_responds(str, "length")) return nil;
    uint64_t length = r_msg2(str, "length", 0, 0, 0, 0);
    uint64_t use = str;
    bool cut = false;
    if (length > maxChars) {
        use = r_msg2(str, "substringToIndex:", maxChars, 0, 0, 0);
        cut = true;
    }
    size_t bufLen = maxChars * 4 + 1;   // UTF-8 takes up to 4 bytes a character
    char *buf = calloc(1, bufLen);
    if (!buf) return nil;
    NSString *out = r_read_nsstring(use, buf, bufLen) ? [NSString stringWithUTF8String:buf] : nil;
    free(buf);
    if (out && cut) out = [out stringByAppendingFormat:@" … (%llu characters in all)", length];
    return out;
}

static NSString *np_object_text(uint64_t obj, const char *selector, size_t maxChars)
{
    if (!r_is_objc_ptr(obj) || !r_responds(obj, selector)) return nil;
    uint64_t str = r_msg2(obj, selector, 0, 0, 0, 0);
    return np_string(str, maxChars);
}

static void np_describe_info(NSMutableString *report, uint64_t info, NSString *indent)
{
    NSString *sectionID = np_object_text(info, "sectionID", 256) ?: @"?";
    NSString *subsectionID = np_object_text(info, "subsectionID", 256);
    NSString *displayName = np_object_text(info, "displayName", 256);
    np_line(report, [NSString stringWithFormat:@"%@section %@%@%@", indent, sectionID,
                     subsectionID.length ? [NSString stringWithFormat:@" / sub %@", subsectionID] : @"",
                     displayName.length ? [NSString stringWithFormat:@" (\"%@\")", displayName] : @""]);

    NSMutableArray<NSString *> *values = [NSMutableArray array];
    NSMutableArray<NSString *> *missing = [NSMutableArray array];
    for (size_t i = 0; i < sizeof(kNPFields) / sizeof(kNPFields[0]); i++) {
        NSString *name = @(kNPFields[i].selector);
        if (!r_responds(info, kNPFields[i].selector)) {
            [missing addObject:name];
            continue;
        }
        uint64_t value = r_msg2(info, kNPFields[i].selector, 0, 0, 0, 0);
        if (kNPFields[i].isBool) value &= 0xff;
        [values addObject:[NSString stringWithFormat:@"%@=%llu", name, value]];
    }
    np_line(report, [NSString stringWithFormat:@"%@  %@", indent, [values componentsJoinedByString:@", "]]);
    if (missing.count)
        np_line(report, [NSString stringWithFormat:@"%@  not on this iOS: %@", indent, [missing componentsJoinedByString:@", "]]);

    NSString *description = np_object_text(info, "description", 2000);
    if (description.length)
        np_line(report, [NSString stringWithFormat:@"%@  description: %@", indent, description]);
}

static void np_describe_subsections(NSMutableString *report, uint64_t info)
{
    if (!r_responds(info, "subsections")) return;
    uint64_t subs = r_msg2(info, "subsections", 0, 0, 0, 0);
    if (!r_is_objc_ptr(subs) || !r_responds(subs, "count")) {
        np_line(report, @"  subsections: none");
        return;
    }
    uint64_t count = r_msg2(subs, "count", 0, 0, 0, 0);
    np_line(report, [NSString stringWithFormat:@"  subsections: %llu", count]);
    for (uint64_t i = 0; i < count && i < NP_MAX_SUBSECTIONS; i++) {
        uint64_t sub = r_msg2(subs, "objectAtIndex:", i, 0, 0, 0);
        if (r_is_objc_ptr(sub)) np_describe_info(report, sub, @"    ");
    }
}

// componentsJoinedByString: on a remote array, read back as one string.
static NSString *np_joined(uint64_t array, const char *separator, size_t maxChars)
{
    if (!r_is_objc_ptr(array)) return nil;
    uint64_t sep = r_nsstr_retained(separator);
    uint64_t joined = r_is_objc_ptr(sep)
        ? r_msg2(array, "componentsJoinedByString:", sep, 0, 0, 0) : 0;
    if (r_is_objc_ptr(sep)) r_release(sep);
    return np_string(joined, maxChars);
}

// Every saved section ID, sorted, one per line.
static void np_list_section_ids(NSMutableString *report, uint64_t keys)
{
    if (!r_is_objc_ptr(keys)) return;
    uint64_t sorted = r_msg2(keys, "sortedArrayUsingSelector:", r_sel("compare:"), 0, 0, 0);
    NSString *text = np_joined(r_is_objc_ptr(sorted) ? sorted : keys, "\n", NP_MAX_LIST_CHARS);
    if (!text.length) {
        np_line(report, @"section IDs: could not be read");
        return;
    }
    np_line(report, @"all saved section IDs:");
    for (NSString *sid in [text componentsSeparatedByString:@"\n"])
        np_line(report, [@"  " stringByAppendingString:sid]);
}

// A C string in SpringBoard, read without crossing into the next page.
static bool np_read_cstr(uint64_t addr, char *out, size_t outLen)
{
    out[0] = '\0';
    if (!addr || outLen < 2) return false;
    size_t n = outLen - 1;
    size_t toPageEnd = NP_PAGE_SIZE - (size_t)(addr & (NP_PAGE_SIZE - 1));
    if (n > toPageEnd) n = toPageEnd;
    if (!remote_read(addr, out, n)) return false;
    out[n] = '\0';
    return true;
}

static void np_class_name(uint64_t obj, char *out, size_t outLen)
{
    uint64_t name = r_dlsym_call(R_TIMEOUT, "object_getClassName", obj, 0, 0, 0, 0, 0, 0, 0);
    if (!np_read_cstr(name, out, outLen)) snprintf(out, outLen, "?");
}

// BBServer's own instance variables, through the runtime only.
static int np_server_ivars(uint64_t serverCls, NPIvar *out, int cap)
{
    uint64_t countBuf = r_dlsym_call(R_TIMEOUT, "calloc", 1, 8, 0, 0, 0, 0, 0, 0);
    if (!countBuf) return 0;
    uint64_t list = r_dlsym_call(R_TIMEOUT, "class_copyIvarList", serverCls, countBuf, 0, 0, 0, 0, 0, 0);
    uint32_t n = 0;
    remote_read(countBuf, &n, sizeof(n));
    r_free(countBuf);
    if (!list) return 0;
    if (n > (uint32_t)cap) n = (uint32_t)cap;
    uint64_t ivars[NP_MAX_IVARS] = {0};
    int found = 0;
    if (n && remote_read(list, ivars, n * sizeof(uint64_t))) {
        for (uint32_t i = 0; i < n; i++) {
            NPIvar *iv = &out[found];
            memset(iv, 0, sizeof(*iv));
            uint64_t name = r_dlsym_call(R_TIMEOUT, "ivar_getName", ivars[i], 0, 0, 0, 0, 0, 0, 0);
            uint64_t type = r_dlsym_call(R_TIMEOUT, "ivar_getTypeEncoding", ivars[i], 0, 0, 0, 0, 0, 0, 0);
            if (!np_read_cstr(name, iv->name, sizeof(iv->name))) continue;
            np_read_cstr(type, iv->type, sizeof(iv->type));
            iv->offset = r_dlsym_call(R_TIMEOUT, "ivar_getOffset", ivars[i], 0, 0, 0, 0, 0, 0, 0);
            found++;
        }
    }
    r_free(list);
    return found;
}

// 1 dictionary, 2 set, 3 array, 0 anything else.
static int np_collection_kind(uint64_t obj)
{
    static const char *const kinds[] = { "NSDictionary", "NSSet", "NSArray" };
    for (int k = 0; k < 3; k++) {
        uint64_t cls = r_class(kinds[k]);
        if (r_is_objc_ptr(cls) && (r_msg2(obj, "isKindOfClass:", cls, 0, 0, 0) & 0xff)) return k + 1;
    }
    return 0;
}

// An object-typed ivar's current value: plain memory read, no message.
static uint64_t np_ivar_object(uint64_t obj, const NPIvar *iv)
{
    if (iv->type[0] != '@' || iv->type[1] == '?') return 0;   // objects only, no blocks
    uint64_t value = 0;
    if (!remote_read(obj + iv->offset, &value, sizeof(value))) return 0;
    return r_is_objc_ptr(value) ? value : 0;
}

// What BBServer holds, to see where bulletins and section infos live on this
// build. Only memory reads, class names and -count / -allKeys on collections.
static void np_dump_server_ivars(NSMutableString *report, uint64_t server, uint64_t serverCls)
{
    NPIvar ivars[NP_MAX_IVARS];
    int n = np_server_ivars(serverCls, ivars, NP_MAX_IVARS);
    np_line(report, [NSString stringWithFormat:@"BBServer instance variables: %d", n]);
    for (int i = 0; i < n; i++) {
        uint64_t value = np_ivar_object(server, &ivars[i]);
        if (!value) {
            np_line(report, [NSString stringWithFormat:@"  %s %s%@", ivars[i].name, ivars[i].type,
                             ivars[i].type[0] == '@' ? @" = nil" : @""]);
            continue;
        }
        char cls[128];
        np_class_name(value, cls, sizeof(cls));
        int kind = np_collection_kind(value);
        if (!kind) {
            np_line(report, [NSString stringWithFormat:@"  %s = %s", ivars[i].name, cls]);
            continue;
        }
        uint64_t count = r_msg2(value, "count", 0, 0, 0, 0);
        NSString *sample = @"";
        if (count && kind == 1) {
            uint64_t keys = r_msg2(value, "allKeys", 0, 0, 0, 0);
            uint64_t key = r_is_objc_ptr(keys) ? r_msg2(keys, "firstObject", 0, 0, 0, 0) : 0;
            uint64_t val = r_is_objc_ptr(key) ? r_msg2(value, "objectForKey:", key, 0, 0, 0) : 0;
            char valCls[128] = "?";
            if (r_is_objc_ptr(val)) np_class_name(val, valCls, sizeof(valCls));
            sample = [NSString stringWithFormat:@", e.g. %@ -> %s", np_string(key, 80) ?: @"?", valCls];
        } else if (count) {
            uint64_t first = r_msg2(value, kind == 2 ? "anyObject" : "firstObject", 0, 0, 0, 0);
            char firstCls[128] = "?";
            if (r_is_objc_ptr(first)) np_class_name(first, firstCls, sizeof(firstCls));
            sample = [NSString stringWithFormat:@", e.g. %s", firstCls];
        }
        np_line(report, [NSString stringWithFormat:@"  %s = %s, %llu item(s)%@", ivars[i].name, cls, count, sample]);
    }
}

NSString *notifprobe_run_in_session(void)
{
    NSMutableString *report = [NSMutableString string];
    np_line(report, @"=== Automation Banners probe (read-only) ===");

    uint64_t serverCls = r_class("BBServer");
    if (!r_is_objc_ptr(serverCls)) {
        np_line(report, @"BBServer class not found in SpringBoard. Nothing to read.");
        return report;
    }

    NSMutableArray<NSString *> *have = [NSMutableArray array], *lack = [NSMutableArray array];
    for (size_t i = 0; i < sizeof(kNPClassSelectors) / sizeof(kNPClassSelectors[0]); i++)
        [(r_responds(serverCls, kNPClassSelectors[i]) ? have : lack) addObject:[@"+" stringByAppendingString:@(kNPClassSelectors[i])]];
    uint64_t server = lockedpreviews_find_bbserver();
    np_line(report, [NSString stringWithFormat:@"BBServer instance: %@", server ? [NSString stringWithFormat:@"0x%llx", server] : @"not found"]);
    if (server) {
        for (size_t i = 0; i < sizeof(kNPServerSelectors) / sizeof(kNPServerSelectors[0]); i++)
            [(r_responds(server, kNPServerSelectors[i]) ? have : lack) addObject:[@"-" stringByAppendingString:@(kNPServerSelectors[i])]];
    }
    np_line(report, [NSString stringWithFormat:@"available: %@", have.count ? [have componentsJoinedByString:@" "] : @"none"]);
    if (lack.count) np_line(report, [NSString stringWithFormat:@"missing: %@", [lack componentsJoinedByString:@" "]]);

    uint64_t saved = r_responds(serverCls, "savedSectionInfo")
        ? r_msg2(serverCls, "savedSectionInfo", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(saved) || !r_responds(saved, "allKeys")) {
        np_line(report, @"savedSectionInfo unavailable.");
        return report;
    }
    uint64_t keys = r_msg2(saved, "allKeys", 0, 0, 0, 0);
    uint64_t total = r_is_objc_ptr(keys) ? r_msg2(keys, "count", 0, 0, 0, 0) : 0;

    uint64_t format = r_nsstr_retained(NP_SECTION_PREDICATE);
    uint64_t predicate = r_is_objc_ptr(format)
        ? r_msg2(r_class("NSPredicate"), "predicateWithFormat:", format, 0, 0, 0) : 0;
    uint64_t matches = (r_is_objc_ptr(keys) && r_is_objc_ptr(predicate))
        ? r_msg2(keys, "filteredArrayUsingPredicate:", predicate, 0, 0, 0) : 0;
    if (r_is_objc_ptr(format)) r_release(format);
    uint64_t count = r_is_objc_ptr(matches) ? r_msg2(matches, "count", 0, 0, 0, 0) : 0;
    np_line(report, [NSString stringWithFormat:@"saved sections: %llu, matching Shortcuts/workflow/automation: %llu", total, count]);
    np_list_section_ids(report, keys);
    if (server) np_dump_server_ivars(report, server, serverCls);

    bool sawShortcuts = false;
    for (uint64_t i = 0; i < count && i < NP_MAX_SECTIONS; i++) {
        uint64_t key = r_msg2(matches, "objectAtIndex:", i, 0, 0, 0);
        uint64_t info = r_is_objc_ptr(key) ? r_msg2(saved, "objectForKey:", key, 0, 0, 0) : 0;
        NSString *keyText = np_string(key, 256) ?: @"?";
        if ([keyText isEqualToString:@"com.apple.shortcuts"]) sawShortcuts = true;
        np_line(report, [NSString stringWithFormat:@"--- [%llu] %@", i, keyText]);
        if (!r_is_objc_ptr(info)) {
            np_line(report, @"  (no section info object)");
            continue;
        }
        np_describe_info(report, info, @"");
        np_describe_subsections(report, info);
    }

    // Not saved yet: Shortcuts never changed from its defaults. Its effective
    // info is not asked for: -[BBServer _sectionInfoForSectionID:effective:]
    // does dispatch_assert_queue(__BBServerQueue), and a remote call runs on
    // another thread, so the assert traps and SpringBoard dies later.
    if (!sawShortcuts)
        np_line(report, @"--- com.apple.shortcuts: not in the saved sections (still on its defaults)");

    np_line(report, @"=== probe finished; nothing was changed ===");
    return report;
}

// ---------------------------------------------------------------------------
// Watch: which collection in BBServer changes while a banner is shown.
//
// BBServer's methods expect its own queue (see above), so none are sent. Its
// collections are reached by reading the ivar pointers from memory, and only
// NSArray / NSDictionary / NSSet getters are sent to them. They are mutable
// and the server's queue may change them meanwhile; that race is kept short
// by taking one array of each part per sample.

typedef enum { NPPartUnknown = 0, NPPartStrings, NPPartSectionIDs, NPPartSkip } NPPartKind;

typedef struct {
    NPPartKind kind;
    uint64_t predicate;          // retained: SELF.class == the element class
    char elementClass[96];
    __unsafe_unretained NSCountedSet *last;
} NPPart;

typedef struct {
    NPIvar ivar;
    int collKind;                // 1 dict (keys, values), 2 set, 3 array
    NPPart parts[2];
} NPWatched;

static const char *np_part_label(const NPWatched *w, int part)
{
    if (w->collKind == 1) return part == 0 ? "keys" : "values";
    return "items";
}

// The part's elements as a remote NSArray (autoreleased in SpringBoard).
static uint64_t np_part_array(uint64_t coll, int collKind, int part)
{
    if (collKind == 1) return r_msg2(coll, part == 0 ? "allKeys" : "allValues", 0, 0, 0, 0);
    if (collKind == 2) return r_msg2(coll, "allObjects", 0, 0, 0, 0);
    return coll;
}

// Decides once what a part holds: strings, objects with a sectionID, or
// something not worth diffing. Needs a non-empty array.
static void np_part_classify(NPPart *p, uint64_t array, uint64_t sectionIDKey)
{
    uint64_t first = r_msg2(array, "firstObject", 0, 0, 0, 0);
    if (!r_is_objc_ptr(first)) return;
    np_class_name(first, p->elementClass, sizeof(p->elementClass));
    uint64_t NSString = r_class("NSString");
    if (r_is_objc_ptr(NSString) && (r_msg2(first, "isKindOfClass:", NSString, 0, 0, 0) & 0xff)) {
        p->kind = NPPartStrings;
        return;
    }
    if (!r_responds(first, "sectionID") || !r_is_objc_ptr(sectionIDKey)) {
        p->kind = NPPartSkip;
        return;
    }
    // valueForKey: raises on an element without sectionID, so only elements
    // of the first one's class are asked.
    uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass", first, 0, 0, 0, 0, 0, 0, 0);
    uint64_t args = r_is_objc_ptr(cls) ? r_msg2(r_class("NSArray"), "arrayWithObject:", cls, 0, 0, 0) : 0;
    uint64_t format = r_nsstr_retained("SELF.class == %@");
    uint64_t pred = (r_is_objc_ptr(args) && r_is_objc_ptr(format))
        ? r_msg2(r_class("NSPredicate"), "predicateWithFormat:argumentArray:", format, args, 0, 0) : 0;
    if (r_is_objc_ptr(format)) r_release(format);
    if (!r_is_objc_ptr(pred)) {
        p->kind = NPPartSkip;
        return;
    }
    r_msg2(pred, "retain", 0, 0, 0, 0);
    p->predicate = pred;
    p->kind = NPPartSectionIDs;
}

static NSCountedSet *np_part_items(NPPart *p, uint64_t array, uint64_t sectionIDKey)
{
    uint64_t strings = array;
    if (p->kind == NPPartSectionIDs) {
        uint64_t same = r_msg2(array, "filteredArrayUsingPredicate:", p->predicate, 0, 0, 0);
        strings = r_is_objc_ptr(same) ? r_msg2(same, "valueForKey:", sectionIDKey, 0, 0, 0) : 0;
    }
    if (!r_is_objc_ptr(strings)) return nil;
    if (!r_msg2(strings, "count", 0, 0, 0, 0)) return [NSCountedSet set];
    NSString *text = np_joined(strings, "\n", NP_MAX_LIST_CHARS);
    if (!text) return nil;
    return [[NSCountedSet alloc] initWithArray:[text componentsSeparatedByString:@"\n"]];
}

static bool np_mentions_shortcuts(NSString *s)
{
    NSString *l = s.lowercaseString;
    return [l containsString:@"shortcut"] || [l containsString:@"workflow"] || [l containsString:@"automation"];
}

// Logs what a part gained and lost since the last sample.
static bool np_part_diff(NSMutableString *report, const NPWatched *w, int part,
                         NSCountedSet *before, NSCountedSet *now, double t)
{
    int lines = 0;
    for (int sign = 0; sign < 2; sign++) {
        NSCountedSet *a = sign == 0 ? now : before, *b = sign == 0 ? before : now;
        for (NSString *item in a) {
            NSUInteger d = [a countForObject:item], o = [b countForObject:item];
            if (d <= o) continue;
            if (lines++ >= NP_WATCH_MAX_LINES) break;
            np_line(report, [NSString stringWithFormat:@"  [%5.1fs] %s %s %@: %@%@%@",
                             t, sign == 0 ? "+" : "-", w->ivar.name, @(np_part_label(w, part)),
                             item, d - o > 1 ? [NSString stringWithFormat:@" (x%lu)", (unsigned long)(d - o)] : @"",
                             np_mentions_shortcuts(item) ? @"   <-- Shortcuts?" : @""]);
        }
    }
    if (lines > NP_WATCH_MAX_LINES)
        np_line(report, [NSString stringWithFormat:@"  [%5.1fs] %s: more changes not shown", t, w->ivar.name]);
    return lines > 0;
}

NSString *notifprobe_watch_in_session(int seconds)
{
    NSMutableString *report = [NSMutableString string];
    np_line(report, [NSString stringWithFormat:@"=== Automation Banners watch (read-only, %d s) ===", seconds]);

    uint64_t serverCls = r_class("BBServer");
    uint64_t server = r_is_objc_ptr(serverCls) ? lockedpreviews_find_bbserver() : 0;
    if (!server) {
        np_line(report, @"BBServer instance not found. Nothing to watch.");
        return report;
    }

    NPIvar ivars[NP_MAX_IVARS];
    int n = np_server_ivars(serverCls, ivars, NP_MAX_IVARS);
    NPWatched *watched = calloc((size_t)(n > 0 ? n : 1), sizeof(NPWatched));
    if (!watched) return report;
    int nw = 0;
    for (int i = 0; i < n; i++) {
        uint64_t value = np_ivar_object(server, &ivars[i]);
        int kind = value ? np_collection_kind(value) : 0;
        if (!kind) continue;
        watched[nw].ivar = ivars[i];
        watched[nw].collKind = kind;
        nw++;
    }
    np_line(report, [NSString stringWithFormat:@"watching %d collection(s) in BBServer; run the automation now", nw]);

    uint64_t sectionIDKey = r_nsstr_retained("sectionID");
    NSMutableArray *keep = [NSMutableArray array];   // owns the NPPart.last sets
    NSDate *start = [NSDate date];
    bool sawAny = false;
    for (int sample = 0; ; sample++) {
        double t = -start.timeIntervalSinceNow;
        for (int i = 0; i < nw; i++) {
            NPWatched *w = &watched[i];
            uint64_t coll = np_ivar_object(server, &w->ivar);   // re-read: may be replaced
            if (!coll) continue;
            uint64_t count = r_msg2(coll, "count", 0, 0, 0, 0);
            if (count > NP_WATCH_MAX_ITEMS) continue;
            int parts = w->collKind == 1 ? 2 : 1;
            for (int part = 0; part < parts; part++) {
                NPPart *p = &w->parts[part];
                if (p->kind == NPPartSkip) continue;
                uint64_t array = count ? np_part_array(coll, w->collKind, part) : 0;
                if (p->kind == NPPartUnknown) {
                    if (!r_is_objc_ptr(array)) continue;   // empty: decide once it has items
                    np_part_classify(p, array, sectionIDKey);
                    if (p->kind == NPPartSkip) {
                        np_line(report, [NSString stringWithFormat:@"  %s %s hold %s: not diffed",
                                         w->ivar.name, np_part_label(w, part), p->elementClass]);
                        continue;
                    }
                    if (p->kind == NPPartUnknown) continue;
                }
                NSCountedSet *now = r_is_objc_ptr(array) ? np_part_items(p, array, sectionIDKey) : [NSCountedSet set];
                if (!now) continue;
                if (p->last && sample > 0) {
                    if (np_part_diff(report, w, part, p->last, now, t)) sawAny = true;
                } else if (sample == 0 && now.count) {
                    np_line(report, [NSString stringWithFormat:@"  %s %s: %lu %s now%@",
                                     w->ivar.name, np_part_label(w, part), (unsigned long)now.count,
                                     p->kind == NPPartSectionIDs ? "section ID(s)" : "string(s)",
                                     [now.allObjects indexOfObjectPassingTest:^BOOL(NSString *s, NSUInteger idx, BOOL *stop) {
                                         return np_mentions_shortcuts(s);
                                     }] != NSNotFound ? @" (one mentions Shortcuts)" : @""]);
                }
                [keep addObject:now];
                p->last = now;
            }
        }
        if (-start.timeIntervalSinceNow >= seconds) break;
        usleep(1000 * 1000);
    }

    for (int i = 0; i < nw; i++)
        for (int part = 0; part < 2; part++)
            if (watched[i].parts[part].predicate) r_release(watched[i].parts[part].predicate);
    if (r_is_objc_ptr(sectionIDKey)) r_release(sectionIDKey);
    free(watched);

    np_line(report, sawAny
        ? @"=== watch finished: the changes above happened while it ran; nothing was changed ==="
        : @"=== watch finished: nothing in BBServer changed. If a banner showed meanwhile, it didn't go through the bulletin server ===");
    return report;
}
