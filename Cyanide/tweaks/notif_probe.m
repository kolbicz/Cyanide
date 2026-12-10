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

// Section IDs that can belong to Shortcuts / its automations.
#define NP_SECTION_PREDICATE \
    "SELF CONTAINS[c] 'shortcut' OR SELF CONTAINS[c] 'workflow' OR SELF CONTAINS[c] 'automation'"
#define NP_MAX_SECTIONS 8
#define NP_MAX_SUBSECTIONS 8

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

    // Not saved yet (Shortcuts never changed from its defaults): ask the
    // server for the effective info it would use.
    if (!sawShortcuts && server && r_responds(server, "_sectionInfoForSectionID:effective:")) {
        uint64_t sid = r_nsstr_retained("com.apple.shortcuts");
        uint64_t info = r_is_objc_ptr(sid)
            ? r_msg2(server, "_sectionInfoForSectionID:effective:", sid, 1, 0, 0) : 0;
        if (r_is_objc_ptr(sid)) r_release(sid);
        np_line(report, @"--- com.apple.shortcuts (effective; not in the saved sections)");
        if (r_is_objc_ptr(info)) {
            np_describe_info(report, info, @"");
            np_describe_subsections(report, info);
        } else {
            np_line(report, @"  the server has no section info for it");
        }
    }

    np_line(report, @"=== probe finished; nothing was changed ===");
    return report;
}
