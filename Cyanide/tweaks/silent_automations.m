//
//  silent_automations.m
//  Cyanide
//
//  See silent_automations.h. Runs in SpringBoard. Only BBServer's public,
//  queue-hopping setter and +savedSectionInfo are sent to the server; its
//  underscore methods assert the server queue and would crash SpringBoard.
//

#import "silent_automations.h"

#import <Foundation/Foundation.h>
#import "locked_previews.h"
#import "remote_objc.h"
#import "../LogTextView.h"

#import <stdio.h>
#import <unistd.h>

#define SA_SECTION_ID "com.apple.shortcuts"
#define SA_AUTH_DENIED 1
#define SA_AUTH_AUTHORIZED 2
#define SA_VERIFY_TRIES 12          // x 250 ms
#define SA_VERIFY_INTERVAL_US 250000

static NSString *const kSAShowPendingKey = @"CyanideAutomationBannersShowPending";

bool silentautomations_show_pending(void)
{
    return [NSUserDefaults.standardUserDefaults boolForKey:kSAShowPendingKey];
}

// Shortcuts' saved section info, or 0. Autoreleased in SpringBoard.
static uint64_t sa_saved_info(uint64_t serverCls, uint64_t sectionID)
{
    if (!r_responds(serverCls, "savedSectionInfo")) return 0;
    uint64_t saved = r_msg2(serverCls, "savedSectionInfo", 0, 0, 0, 0);
    if (!r_is_objc_ptr(saved) || !r_responds(saved, "objectForKey:")) return 0;
    uint64_t info = r_msg2(saved, "objectForKey:", sectionID, 0, 0, 0);
    return r_is_objc_ptr(info) ? info : 0;
}

// authorizationStatus of a section info, or -1.
static long sa_auth_status(uint64_t info)
{
    if (!info || !r_responds(info, "sectionInfoSettings")) return -1;
    uint64_t settings = r_msg2(info, "sectionInfoSettings", 0, 0, 0, 0);
    if (!r_is_objc_ptr(settings) || !r_responds(settings, "authorizationStatus")) return -1;
    return (long)r_msg2(settings, "authorizationStatus", 0, 0, 0, 0);
}

SilentAutomationsResult silentautomations_set_in_session(bool hide)
{
    const char *what = hide ? "hide" : "show";
    uint64_t serverCls = r_class("BBServer");
    uint64_t infoCls = r_class("BBSectionInfo");
    if (!r_is_objc_ptr(serverCls) || !r_is_objc_ptr(infoCls)) {
        log_user("[SILENTAUTO] BBServer / BBSectionInfo not found in SpringBoard. Nothing was changed.\n");
        return SilentAutomationsUnsupported;
    }
    uint64_t server = lockedpreviews_find_bbserver();
    if (!server) {
        log_user("[SILENTAUTO] The bulletin server wasn't found in SpringBoard. Nothing was changed.\n");
        return SilentAutomationsFailed;
    }
    if (!r_responds(server, "setSectionInfo:forSectionID:") ||
        !r_responds(infoCls, "defaultSectionInfoForType:")) {
        log_user("[SILENTAUTO] This iOS lacks the notification-settings methods Cyanide uses. Nothing was changed.\n");
        return SilentAutomationsUnsupported;
    }

    uint64_t sectionID = r_nsstr_retained(SA_SECTION_ID);
    if (!r_is_objc_ptr(sectionID)) {
        log_user("[SILENTAUTO] Could not create a string in SpringBoard. Nothing was changed.\n");
        return SilentAutomationsFailed;
    }

    // Start from what is saved, if anything, so other Shortcuts settings
    // stay as they are; else from the defaults for an app section.
    uint64_t saved = sa_saved_info(serverCls, sectionID);
    long before = sa_auth_status(saved);
    uint64_t info = 0;
    if (saved) {
        info = r_msg2(saved, "copy", 0, 0, 0, 0);                                   // +1
    } else {
        uint64_t fresh = r_msg2(infoCls, "defaultSectionInfoForType:", 0, 0, 0, 0);
        if (r_is_objc_ptr(fresh)) info = r_msg2(fresh, "retain", 0, 0, 0, 0);      // +1
    }
    printf("[SILENTAUTO] %s: section %s %s (authorizationStatus %ld)\n", what, SA_SECTION_ID,
           saved ? "is saved" : "isn't saved yet; starting from the defaults", before);

    SilentAutomationsResult result = SilentAutomationsFailed;
    uint64_t settings = r_is_objc_ptr(info) && r_responds(info, "sectionInfoSettings")
        ? r_msg2(info, "sectionInfoSettings", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(settings) || !r_responds(settings, "setAuthorizationStatus:") ||
        !r_responds(info, "setSectionID:")) {
        log_user("[SILENTAUTO] Could not build Shortcuts' notification settings. Nothing was changed.\n");
    } else {
        long want = hide ? SA_AUTH_DENIED : SA_AUTH_AUTHORIZED;
        // setSectionInfo: drops the change unless info.sectionID matches.
        r_msg2(info, "setSectionID:", sectionID, 0, 0, 0);
        r_msg2(settings, "setAuthorizationStatus:", (uint64_t)want, 0, 0, 0);
        r_msg2(server, "setSectionInfo:forSectionID:", info, sectionID, 0, 0);

        // The server applies it on its own queue; read it back once saved.
        long after = -1;
        for (int i = 0; i < SA_VERIFY_TRIES && after != want; i++) {
            usleep(SA_VERIFY_INTERVAL_US);
            after = sa_auth_status(sa_saved_info(serverCls, sectionID));
        }
        printf("[SILENTAUTO] %s: saved authorizationStatus now %ld (wanted %ld)\n", what, after, want);
        result = after == want ? SilentAutomationsDone : SilentAutomationsUnconfirmed;
        // Hidden (or maybe hidden): a switch-off must show them again.
        // Shown: nothing left to undo.
        if (hide) [NSUserDefaults.standardUserDefaults setBool:YES forKey:kSAShowPendingKey];
        else if (result == SilentAutomationsDone)
            [NSUserDefaults.standardUserDefaults removeObjectForKey:kSAShowPendingKey];
        if (result == SilentAutomationsUnconfirmed)
            log_user("[SILENTAUTO] The change was sent, but SpringBoard hasn't saved it yet. "
                     "Run an automation to check, or tap again.\n");
    }

    if (r_is_objc_ptr(info)) r_msg2(info, "release", 0, 0, 0, 0);
    r_msg2(sectionID, "release", 0, 0, 0, 0);
    return result;
}
