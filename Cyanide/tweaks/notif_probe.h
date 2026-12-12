//
//  notif_probe.h
//  Cyanide
//
//  Automation Banners probe (read-only). Shortcuts' "Running your
//  automation" banners are notifications of the Shortcuts app, kept by the
//  bulletin server (BulletinBoard, in SpringBoard). Before anything is
//  changed, this reads what that server has saved for every section whose ID
//  mentions Shortcuts, workflow or automation: the section info as SpringBoard
//  describes it, the alert/banner fields one by one, its subsections, and
//  which section-info setters the server offers on this iOS build.
//
//  It only sends getters, each one after a respondsToSelector: check, so a
//  selector missing on this iOS version is reported instead of raising in
//  SpringBoard. Nothing is written.
//

#ifndef notif_probe_h
#define notif_probe_h

#import <Foundation/Foundation.h>

// Needs an open SpringBoard session. Returns the report (also logged).
NSString *notifprobe_run_in_session(void);

// For `seconds`, samples every collection BBServer holds once a second and
// logs what is added or removed: run an automation meanwhile to see where
// its banner lands. Read-only; sends no BBServer methods. Needs a session.
NSString *notifprobe_watch_in_session(int seconds);

#endif /* notif_probe_h */
