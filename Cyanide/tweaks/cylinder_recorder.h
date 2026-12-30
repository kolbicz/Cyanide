//
//  cylinder_recorder.h
//  Cyanide
//
//  Runs Cylinder's effect scripts here, in Cyanide, over a whole page swipe and
//  keeps what they do to the page and its icons as keyframes. Knows nothing of
//  SpringBoard, so the tests can run every effect on the Mac.
//

#ifndef cylinder_recorder_h
#define cylinder_recorder_h

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

// The screen and a page's grid, as SpringBoard has them.
typedef struct {
    CGSize page, screen;
    long columns, rows, maxIcons;
    double looseness;      // 0 or 1: exact to the eye; more: fewer keyframes
    // Where the first cell is and how far apart cells are. 0 if not known: then
    // rows are told apart by the icons themselves, so an empty one isn't seen.
    // Columns can go right to left, with a negative width.
    CGPoint firstCell;
    CGSize cellPitch;
} CylGeometry;

// What happens to one layer from "one page to the right" (time 0) through "in
// place" (time 1/2) to "one page to the left" (time 1). Either may be nil: the
// effect leaves that alone.
@interface CylTrack : NSObject
@property (nonatomic) CAKeyframeAnimation *move;    // "transform", on top of the layer's own
@property (nonatomic) CAKeyframeAnimation *fade;    // "opacity"
@end

@interface CylRecording : NSObject
@property (nonatomic) CylTrack *page;                  // nil if icons move by themselves
@property (nonatomic) NSArray<CylTrack *> *icons;      // in the order given; nil if only the page moves
@property (nonatomic) NSUInteger keyframes;
@property (nonatomic) BOOL tilts;                      // some edge is ever not upright or level
@end

// Effects are named "author/effect", or just "effect" for Cyanide's own.
NSArray<NSString *> *cyl_all_effects(void);
NSString *cyl_effect_title(NSString *effect);
NSString *cyl_effect_author(NSString *effect);

// Runs `effects` one after the other, as Cylinder does. `icons` are frames on
// the page, in reading order. If the effect moves the page and also its icons,
// or `onIcons` is set, the page's part is worked into the icons' tracks, so only
// one kind of layer ever needs animations. nil and `error` if a script fails.
CylRecording *cyl_record(NSArray<NSString *> *effects, CylGeometry geometry, NSArray<NSValue *> *icons,
                         BOOL onIcons, NSString **error);

#endif /* cylinder_recorder_h */
