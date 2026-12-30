//
//  circleicons.h
//  Cyanide
//
//  Circle Icons: round app and folder icons on the home screen and in the Dock.
//  Applied once; nothing runs afterwards.
//

#ifndef circleicons_h
#define circleicons_h

#import <stdbool.h>

// Both need an open SpringBoard session.
bool circleicons_apply_in_session(void);
bool circleicons_stop_in_session(void);

#endif /* circleicons_h */
