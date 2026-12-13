//
//  silent_automations.h
//  Cyanide
//
//  Hide Automation Banners. Shortcuts' "Running your automation" banner is
//  posted by siriactionsd through UNUserNotificationCenter under the
//  Shortcuts app's bundle ID (-[WFUserNotificationManager init]:
//  initWithBundleIdentifier:VCCurrentPlatformShortcutsAppBundleIdentifier),
//  so it obeys the notification settings of the com.apple.shortcuts section
//  in SpringBoard's bulletin server. iOS never saves a section for it, so Settings › Notifications doesn't list Shortcuts and
//  the switch can't be reached.
//
//  This writes that section the way Settings' own switch does:
//  -[BBServer setSectionInfo:forSectionID:] (it queues the work onto the
//  bulletin server's own queue, so unlike BBServer's underscore methods it is
//  safe to send from Cyanide's thread), with sectionInfoSettings
//  .authorizationStatus = denied (1) to hide, authorized (2) to show again.
//  BBServer saves it to disk like any other app's notification setting: it
//  survives reboots and needs no tweak running. siriactionsd isn't touched,
//  and the automations still run. Every Shortcuts notification goes, not
//  only the automation banner.
//

#ifndef silent_automations_h
#define silent_automations_h

#import <stdbool.h>

typedef enum {
    SilentAutomationsDone = 0,        // saved, and read back from the server
    SilentAutomationsUnconfirmed,     // sent, but not seen in the saved settings yet
    SilentAutomationsUnsupported,     // this iOS lacks a method Cyanide needs
    SilentAutomationsFailed,
} SilentAutomationsResult;

// Needs the SpringBoard channel open (callers hold settings_rc_lock()).
// hide: Shortcuts notifications off; !hide: back on.
SilentAutomationsResult silentautomations_set_in_session(bool hide);
// Saved authorizationStatus of Shortcuts' notifications: 1 denied (hidden),
// 2 authorized, other UNAuthorizationStatus values as saved, -1 if nothing
// is saved (iOS defaults: shown). Needs the SpringBoard channel open.
long silentautomations_status_in_session(void);

#endif /* silent_automations_h */
