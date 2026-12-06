//
//  switcher_autoclose.h
//  Cyanide
//
//  Auto-Close Switcher Cards: when one of the listed apps quits, SpringBoard
//  removes its App Switcher card, as if it had been swiped away. Meant for
//  helper apps that open another app and exit (a push receiver that opens a
//  chat, a launcher): they otherwise leave an empty card behind every time.
//
//  Everything lives in SpringBoard for the rest of its life: an observer of
//  each listed app's exit notification. It covers every later launch of the
//  app, nothing runs in Cyanide afterwards, and a respring removes it.
//

#ifndef switcher_autoclose_h
#define switcher_autoclose_h

#import <Foundation/Foundation.h>
#import <stdbool.h>

// bundleIDs: the apps whose cards should go. Needs an open SpringBoard session.
bool autoclose_apply_in_session(NSArray<NSString *> *bundleIDs);
bool autoclose_stop_in_session(void);
void autoclose_forget_remote_state(void);

#endif /* switcher_autoclose_h */
