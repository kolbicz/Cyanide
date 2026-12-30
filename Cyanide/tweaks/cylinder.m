//
//  cylinder.m
//  Cyanide
//
//  See cylinder.h.
//
//  The effect is worked out here, once, and sent to SpringBoard as ordinary
//  Core Animation keyframes. The idea of scrubbing baked animations from the
//  scroll position with NSInvocations comes from ossieandco's Cylinder Live
//  (lara-f2 pull request 238, AGPL-3.0); the effects are after Cylinder by
//  Reed Weichler and Ryan Nair, whose scripts cylinder_recorder.m runs. This is
//  a separate implementation.
//
//  Time is measured in points of scrolling. A page whose left edge is at P has
//  animations that begin at P - W and last 2W "seconds". While the user swipes,
//  the page layers are stopped (speed 0) and their timeOffset is the scroll
//  view's bounds.origin.x, as is. So a frame costs one key path read and one
//  setValue:forKey: on the page layers, with nothing to calculate:
//
//    tick    every frame of a swipe, from a UIUpdateLink, after the scroll view
//            moved and before the frame is committed, so it is never late
//    wake    a swipe begins: gives icons near the screen that are new or have
//            moved their animation, stops the page layers, turns the link on
//    settle  a scroll ends: once the run loop is out of its tracking mode, and
//            if a page is in place then, lets the page layers run again and
//            turns the link off. Their clock is moved far past every baked
//            animation, so those do nothing at rest, whatever the uptime is.
//            Not at once: a quick flick begins and ends its drag in one event,
//            with the page still in place, and only then starts to move.
//    tidy    a moment after that, if no swipe has begun: looks at the icons of
//            every page, so a swipe has only its neighbours to look at. This
//            took most of a 120 Hz frame on a home screen with many pages.
//
//  Each of these is an NSArray of NSInvocations run with
//  -makeObjectsPerformSelector:@selector(invoke). They pass values through a
//  few malloc'd cells: -getReturnValue: writes one, -setArgument:atIndex: reads
//  it. Conditions pick which array runs. NSExpression only reads and compares.
//
//  Everything hangs off the scroll view's layer (CALayer keeps any key), so it
//  is found again after Cyanide restarts and goes away with SpringBoard.
//
//  Checked against SpringBoardHome of iOS 18.5 (22F77). SpringBoard there only
//  builds the icon columns that are on screen, and its folder view has no
//  setting for that (-setIconVisibilityHandling: is new in 27.0). So each page
//  gets the assertion SpringBoard itself takes to show all of a page's icons.
//  It lives as long as the effect.
//

#import "cylinder.h"
#import "cylinder_recorder.h"
#import "remote_objc.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <stdio.h>

// Pages with animations ready beyond the last one, for pages added later.
#define CYL_SPARE_PAGES 2
#define CYL_MAX_ANIMATIONS 2500
// With more keyframes than this, they are made again less exactly.
#define CYL_MANY_KEYFRAMES 20000
// Layers one bind pass can handle; more are done by the next pass.
#define CYL_LOOP_DOUBLINGS 7
// Local time of the page layers at rest starts here.
#define CYL_REST_TIME 1.0e7
#define CYL_CHUNK 16384
// Seconds from the end of a swipe to `tidy`.
#define CYL_TIDY_DELAY 0.3
// Seconds from the end of a scroll to a look whether it is over.
#define CYL_SETTLE_DELAY 0.1
// How many layers deep an icon's edges are smoothed.
#define CYL_SMOOTH_DEPTH 6

// Animation key, and the keys on the scroll view's layer and icon layers.
#define CYL_ANIM   "cyanideCylinder"
#define CYL_STATE  "cylState"
#define CYL_KEY    "cylKey"      // on a bound layer: which animation it has
#define CYL_SMOOTH "cylSmooth"   // on an icon that was looked at: 1; on a layer that was changed: 2

// Cell numbers.
enum { C_RUN, C_PAGES, C_X, C_ENUM, C_LAYER, C_KEY, C_ANIM, C_TODO, C_LEVEL, C_ROUGH, C_COUNT };
// Places in the state array.
enum { S_KEEP, S_WAKE, S_START, S_SETTLE, S_LINK, S_SHOWN, S_TIDY, S_FINISH, S_COUNT };

// The effects in a setting, one per line, without any that don't exist.
static NSArray<NSString *> *cyl_chosen(NSString *setting)
{
    NSArray<NSString *> *all = cyl_all_effects();
    NSMutableArray<NSString *> *chosen = [NSMutableArray array];
    for (NSString *name in [setting componentsSeparatedByString:@"\n"])
        if ([all containsObject:name] && ![chosen containsObject:name]) [chosen addObject:name];
    return chosen.count ? chosen : @[all.firstObject];
}

NSString *cylinder_effect_summary(NSString *setting)
{
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    for (NSString *name in cyl_chosen(setting)) [titles addObject:cyl_effect_title(name)];
    return [titles componentsJoinedByString:@" + "];
}

#pragma mark - Baking

// Where a layer belongs in the table. Icon centres are whole thirds of a point;
// the quarter keeps them away from the rounding edge. Must match cyl_key_format.
static double cyl_key(double x, double y, long page)
{
    return floor(x + 0.25) + 4096.0 * floor(y + 0.25) + 16777216.0 * page;
}

static NSString *cyl_key_format(NSString *l, double width, bool perIcon)
{
    if (!perIcon) return [NSString stringWithFormat:@"(floor:(%@position.x / %.6f))", l, width];
    return [NSString stringWithFormat:
        @"(floor:(%@position.x + 0.25) + 4096.0 * floor:(%@position.y + 0.25) + 16777216.0 * floor:(%@superlayer.position.x / %.6f))",
        l, l, l, width];
}

// Left to right, then top to bottom, as Cylinder numbers a page's icons. A
// widget comes where its top left corner is.
static NSArray<NSValue *> *cyl_reading_order(NSArray<NSValue *> *icons)
{
    return [icons sortedArrayUsingComparator:^NSComparisonResult(NSValue *a, NSValue *b) {
        const CGPoint p = a.CGRectValue.origin, q = b.CGRectValue.origin;
        const long rowA = lround(p.y / 16), rowB = lround(q.y / 16);
        if (rowA != rowB) return rowA < rowB ? NSOrderedAscending : NSOrderedDescending;
        return p.x < q.x ? NSOrderedAscending : p.x > q.x ? NSOrderedDescending : NSOrderedSame;
    }];
}

typedef struct {
    long firstPage, lastPage;
    CylGeometry geometry;
} CylLayout;

// One layer's animation, for the page number it is on.
static CAAnimation *cyl_animation(CylTrack *track, long page, double w)
{
    NSMutableArray<CAKeyframeAnimation *> *parts = [NSMutableArray array];
    if (track.move) [parts addObject:track.move];
    if (track.fade) [parts addObject:track.fade];
    if (!parts.count) return nil;
    for (CAKeyframeAnimation *part in parts) part.duration = 2 * w;
    CAAnimation *animation;
    if (parts.count == 1) {
        // Copied for its own beginTime, but with the same keyframes, so the
        // archive holds them once.
        CAKeyframeAnimation *copy = [parts[0] copy];
        copy.values = parts[0].values;
        copy.keyTimes = parts[0].keyTimes;
        animation = copy;
    } else {
        CAAnimationGroup *group = [CAAnimationGroup animation];
        group.animations = parts;
        group.duration = 2 * w;
        animation = group;
    }
    // Never exactly 0: Core Animation takes that for "now".
    animation.beginTime = (page - 1) * w + 0.001;
    animation.removedOnCompletion = NO;
    return animation;
}

static double cyl_key_of(NSValue *icon, long page)
{
    const CGRect frame = icon.CGRectValue;
    return cyl_key(CGRectGetMidX(frame), CGRectGetMidY(frame), page);
}

// {key: animation} for every page and place, or nil and why. `pages` has the
// icons' frames for each page number. An effect can depend on all the icons of
// a page, so each page is recorded with its own; equal pages share one. A place
// that is free now gets what it does on a page with every place taken, for icons
// that are added later.
static NSDictionary<NSNumber *, CAAnimation *> *cyl_bake(NSArray<NSString *> *effects, CylLayout layout,
                                                         NSDictionary<NSNumber *, NSArray<NSValue *> *> *pages,
                                                         bool *perIcon, bool *tilts, NSString **problem)
{
    const double w = layout.geometry.page.width;
    // The places of plain icons: those of the most common size.
    NSCountedSet<NSValue *> *sizes = [NSCountedSet set];
    for (NSArray<NSValue *> *icons in pages.allValues)
        for (NSValue *icon in icons) [sizes addObject:[NSValue valueWithCGSize:icon.CGRectValue.size]];
    NSValue *usual = nil;
    for (NSValue *size in sizes) if (!usual || [sizes countForObject:size] > [sizes countForObject:usual]) usual = size;
    NSMutableDictionary<NSNumber *, NSValue *> *places = [NSMutableDictionary dictionary];
    for (NSArray<NSValue *> *icons in pages.allValues)
        for (NSValue *icon in icons)
            if (CGSizeEqualToSize(icon.CGRectValue.size, usual.CGSizeValue)) places[@(cyl_key_of(icon, 0))] = icon;
    NSArray<NSValue *> *full = cyl_reading_order(places.allValues);

    NSArray<NSArray<NSValue *> *> *layouts = [NSSet setWithArray:pages.allValues].allObjects;
    CylRecording *whole = cyl_record(effects, layout.geometry, full, NO, problem);
    if (!whole) return nil;
    *perIcon = whole.icons != nil;
    *tilts = whole.tilts;

    NSMutableDictionary<NSNumber *, CAAnimation *> *table = [NSMutableDictionary dictionary];
    if (!*perIcon) {
        for (long page = layout.firstPage; page <= layout.lastPage + CYL_SPARE_PAGES; page++)
            table[@((double)page)] = cyl_animation(whole.page, page, w);
        return table;
    }

    __block NSString *failed = nil;
    NSMutableDictionary<NSArray *, CylRecording *> *recordings = [NSMutableDictionary dictionary];
    for (int attempt = 0; attempt < 2; attempt++) {
        CylGeometry geometry = layout.geometry;
        geometry.looseness = attempt ? 4 : 1;
        if (attempt) whole = cyl_record(effects, geometry, full, YES, &failed) ?: whole;
        dispatch_apply(layouts.count, DISPATCH_APPLY_AUTO, ^(size_t i) {
            NSString *why = nil;
            CylRecording *recording = cyl_record(effects, geometry, layouts[i], YES, &why);
            @synchronized (recordings) {
                recordings[layouts[i]] = recording;
                if (!recording) failed = why;
            }
        });
        NSUInteger keyframes = whole.keyframes;
        for (CylRecording *recording in recordings.allValues) keyframes += recording.keyframes;
        printf("[CYLINDER] %lu different page(s), %lu keyframes\n", (unsigned long)layouts.count, (unsigned long)keyframes);
        if (failed || keyframes <= CYL_MANY_KEYFRAMES) break;
    }
    if (failed) { *problem = failed; return nil; }

    for (long page = layout.firstPage; page <= layout.lastPage + CYL_SPARE_PAGES; page++) {
        for (NSUInteger i = 0; i < full.count; i++)
            table[@(cyl_key_of(full[i], page))] = cyl_animation(whole.icons[i], page, w);
        NSArray<NSValue *> *icons = pages[@(page)];
        CylRecording *own = icons ? recordings[icons] : nil;
        for (NSUInteger i = 0; i < own.icons.count; i++)
            table[@(cyl_key_of(icons[i], page))] = cyl_animation(own.icons[i], page, w);
    }
    return table;
}

#pragma mark - Remote basics

static uint64_t cyl_send(uint64_t obj, const char *sel, uint64_t a0, uint64_t a1)
{
    return r_is_objc_ptr(obj) ? r_msg2(obj, sel, a0, a1, 0, 0) : 0;
}

static uint64_t cyl_main(uint64_t obj, const char *sel, uint64_t a0, uint64_t a1)
{
    return r_is_objc_ptr(obj) ? r_msg2_main(obj, sel, a0, a1, 0, 0) : 0;
}

static uint64_t cyl_calloc(size_t size)
{
    return r_dlsym_call(R_TIMEOUT, "calloc", 1, size, 0, 0, 0, 0, 0, 0);
}

// [obj sel:@"key"] or [obj sel:value forKey:@"key"], on the main thread.
static uint64_t cyl_get(uint64_t obj, const char *key)
{
    uint64_t k = r_nsstr_retained(key);
    uint64_t v = r_is_objc_ptr(k) ? cyl_main(obj, "valueForKey:", k, 0) : 0;
    if (r_is_objc_ptr(k)) r_release(k);
    return r_is_objc_ptr(v) ? v : 0;
}

static bool cyl_set(uint64_t obj, const char *key, uint64_t value)
{
    uint64_t k = r_nsstr_retained(key);
    if (!r_is_objc_ptr(k)) return false;
    cyl_main(obj, "setValue:forKey:", value, k);
    bool ok = r_last_main_ok();
    r_release(k);
    return ok;
}

static uint64_t cyl_number(double value)
{
    // Strings avoid a floating point argument.
    char text[40];
    snprintf(text, sizeof(text), "%.17g", value);
    uint64_t s = r_nsstr_retained(text);
    uint64_t cls = r_class("NSDecimalNumber");
    uint64_t n = r_is_objc_ptr(s) ? cyl_send(cls, "decimalNumberWithString:", s, 0) : 0;
    if (r_is_objc_ptr(s)) r_release(s);
    return n;
}

#pragma mark - The home screen

typedef struct {
    uint64_t folderView, scrollView, layer;
    double screenHeight;
} CylHome;

static double cyl_scene_screen_height(uint64_t scene)
{
    if (!r_is_objc_ptr(scene) || !r_responds(scene, "screen")) return 0;
    uint64_t screen = cyl_main(scene, "screen", 0, 0);
    if (!r_is_objc_ptr(screen)) return 0;
    CGRect bounds = CGRectZero;
    if (!r_msg2_main_struct_ret(screen, "bounds", &bounds, sizeof(bounds),
                                NULL, 0, NULL, 0, NULL, 0, NULL, 0)) return 0;
    return bounds.size.height;
}

static bool cyl_home_from_folder_view(uint64_t folderView, double screenHeight, CylHome *home)
{
    memset(home, 0, sizeof(*home));
    if (!r_is_objc_ptr(folderView)) return false;
    static const char *const needed[] = {
        "scrollView", "iconListViews", "updateVisibleColumnRange",
    };
    for (size_t i = 0; i < sizeof(needed) / sizeof(needed[0]); i++)
        if (!r_responds(folderView, needed[i])) return false;
    home->folderView = folderView;
    home->scrollView = cyl_main(folderView, "scrollView", 0, 0);
    home->layer = cyl_main(home->scrollView, "layer", 0, 0);
    home->screenHeight = screenHeight;
    return r_is_objc_ptr(home->scrollView) && r_is_objc_ptr(home->layer);
}

static bool cyl_home_from_manager(uint64_t manager, double screenHeight, CylHome *home)
{
    if (!r_is_objc_ptr(manager)) return false;
    uint64_t root = r_responds(manager, "rootFolderController")
        ? cyl_main(manager, "rootFolderController", 0, 0) : 0;
    if (!r_is_objc_ptr(root) && r_responds(manager, "_rootFolderController"))
        root = cyl_main(manager, "_rootFolderController", 0, 0);
    if (!r_is_objc_ptr(root) || !r_responds(root, "folderView")) return false;
    return cyl_home_from_folder_view(cyl_main(root, "folderView", 0, 0),
                                     screenHeight, home);
}

static bool cyl_home_from_controller(uint64_t controller, uint64_t scene, CylHome *home)
{
    if (!r_is_objc_ptr(controller)) return false;
    double screenHeight = cyl_scene_screen_height(scene);
    uint64_t manager = r_responds(controller, "iconManager")
        ? cyl_main(controller, "iconManager", 0, 0) : 0;
    if (cyl_home_from_manager(manager, screenHeight, home)) return true;

    if (r_responds(controller, "rootFolderController")) {
        uint64_t root = cyl_main(controller, "rootFolderController", 0, 0);
        if (r_is_objc_ptr(root) && r_responds(root, "folderView") &&
            cyl_home_from_folder_view(cyl_main(root, "folderView", 0, 0),
                                      screenHeight, home)) return true;
    }
    if (r_responds(controller, "folderView")) {
        return cyl_home_from_folder_view(cyl_main(controller, "folderView", 0, 0),
                                         screenHeight, home);
    }
    return false;
}

// iPhone Duo has one home screen per display scene. The old sharedInstance
// path only found the main display's controller. Keep that path for every
// device, then add each connected scene's homeScreenController and de-duplicate.
static int cyl_find_homes(CylHome *homes, int cap)
{
    if (!homes || cap <= 0) return 0;
    int count = 0;
    CylHome home;

    uint64_t controller = cyl_main(r_class("SBIconController"), "sharedInstance", 0, 0);
    uint64_t manager = r_responds(controller, "iconManager")
        ? cyl_main(controller, "iconManager", 0, 0) : 0;
    if (cyl_home_from_manager(manager, 0, &home)) homes[count++] = home;

    uint64_t appClass = r_class("UIApplication");
    uint64_t app = r_is_objc_ptr(appClass)
        ? cyl_main(appClass, "sharedApplication", 0, 0) : 0;
    if (r_is_objc_ptr(app) && r_responds(app, "connectedScenes")) {
        uint64_t set = r_msg2_main_retained(app, "connectedScenes");
        uint64_t scenes = r_is_objc_ptr(set) && r_responds(set, "allObjects")
            ? r_msg2_main_retained(set, "allObjects") : 0;
        if (r_is_objc_ptr(scenes)) {
            uint64_t sceneCount = cyl_send(scenes, "count", 0, 0);
            for (uint64_t i = 0; i < sceneCount && i < 16 && count < cap; i++) {
                uint64_t scene = cyl_send(scenes, "objectAtIndex:", i, 0);
                if (!r_is_objc_ptr(scene) || !r_responds(scene, "homeScreenController"))
                    continue;
                uint64_t sceneHome = cyl_main(scene, "homeScreenController", 0, 0);
                if (!cyl_home_from_controller(sceneHome, scene, &home)) continue;
                bool seen = false;
                for (int j = 0; j < count; j++) {
                    if (homes[j].folderView == home.folderView ||
                        homes[j].scrollView == home.scrollView) {
                        seen = true;
                        break;
                    }
                }
                if (!seen) homes[count++] = home;
            }
            r_release(scenes);
        }
        if (r_is_objc_ptr(set)) r_release(set);
    }
    return count;
}

// SpringBoard archives what is asked for, so nothing has to be read one by one.
static id cyl_read_archived(uint64_t object, NSSet<Class> *classes)
{
    uint64_t data = cyl_main(r_class("NSKeyedArchiver"), "archivedDataWithRootObject:", object, 0);
    if (!r_is_objc_ptr(data)) return nil;
    cyl_send(data, "retain", 0, 0);
    uint64_t length = cyl_send(data, "length", 0, 0), bytes = cyl_send(data, "bytes", 0, 0);
    NSMutableData *local = nil;
    if (bytes && length && length < (4u << 20)) {
        local = [NSMutableData dataWithLength:length];
        if (!remote_read(bytes, local.mutableBytes, length)) local = nil;
    }
    r_release(data);
    return local ? [NSKeyedUnarchiver unarchivedObjectOfClasses:classes fromData:local error:nil] : nil;
}

// A whole number that a page reports about its grid; 0 if it doesn't say.
static long cyl_grid_value(uint64_t list, const char *sel)
{
    if (!r_responds(list, sel)) return 0;
    uint64_t value = cyl_main(list, sel, 0, 0);
    return r_last_main_ok() && value > 0 && value <= 1024 ? (long)value : 0;
}

// Where SpringBoard puts the first cell of a page's grid, and the next ones. The
// two numbers of a coordinate have changed places between iOS versions, so this
// looks at which way each one goes. A widget can cover the cells asked for on one
// page, so others are tried.
static void cyl_read_grid(uint64_t lists, NSUInteger count, CylGeometry *g, NSArray<NSArray<NSValue *> *> *pages)
{
    static const uint64_t cells[3][2] = { { 1, 1 }, { 2, 1 }, { 1, 2 } };
    for (NSUInteger p = 0; p < count && p < 4; p++) {
        uint64_t list = cyl_main(lists, "objectAtIndex:", p, 0);
        if (!r_responds(list, "originForIconAtCoordinate:")) return;
        CGPoint at[3] = {{0}};
        for (int i = 0; i < 3; i++)
            if (!r_msg2_main_struct_ret(list, "originForIconAtCoordinate:", &at[i], sizeof(at[i]),
                                        cells[i], sizeof(cells[i]), NULL, 0, NULL, 0, NULL, 0)) return;
        const bool columnFirst = fabs(at[1].x - at[0].x) > fabs(at[1].y - at[0].y);
        const CGPoint column = at[columnFirst ? 1 : 2], row = at[columnFirst ? 2 : 1];
        const CGSize pitch = CGSizeMake(column.x - at[0].x, row.y - at[0].y);
        if (!(fabs(pitch.width) > 20 && fabs(pitch.width) < 1000 && pitch.height > 20 && pitch.height < 1000)) continue;
        // The icons that are there have to agree.
        for (NSArray<NSValue *> *icons in pages)
            for (NSValue *icon in icons) {
                const double x = (icon.CGRectValue.origin.x - at[0].x) / pitch.width, y = (icon.CGRectValue.origin.y - at[0].y) / pitch.height;
                if (fabs(x - round(x)) > 0.25 || fabs(y - round(y)) > 0.25) return;
            }
        g->firstCell = at[0];
        g->cellPitch = pitch;
        return;
    }
}

// Where the pages are, and the frames of the icons on each, in reading order.
static bool cyl_read_layout(const CylHome *home, CylLayout *layout, NSMutableDictionary<NSNumber *, NSArray<NSValue *> *> *pages)
{
    memset(layout, 0, sizeof(*layout));
    CGRect scroll = CGRectZero;
    if (!r_msg2_main_struct_ret(home->layer, "bounds", &scroll, sizeof(scroll),
                                NULL, 0, NULL, 0, NULL, 0, NULL, 0) || scroll.size.width < 100) return false;
    const double width = scroll.size.width;

    static const char *const paths[] = {
        "iconListViews.layer.position", "iconListViews.layer.bounds", "iconListViews.layer.sublayers.position",
        "iconListViews.layer.sublayers.bounds", "iconListViews.layer.sublayers.delegate.class.description",
    };
    NSArray *read[5] = {0};
    NSSet<Class> *classes = [NSSet setWithObjects:NSArray.class, NSValue.class, NSString.class, NSNull.class, nil];
    for (int i = 0; i < 5; i++) {
        uint64_t path = r_nsstr_retained(paths[i]);
        uint64_t value = r_is_objc_ptr(path) ? cyl_main(home->folderView, "valueForKeyPath:", path, 0) : 0;
        if (r_is_objc_ptr(path)) r_release(path);
        if (r_is_objc_ptr(value)) read[i] = cyl_read_archived(value, classes);
        if (![read[i] isKindOfClass:NSArray.class] || read[i].count == 0 || read[i].count != read[0].count) {
            printf("[CYLINDER] could not read %s\n", paths[i]);
            return false;
        }
    }

    layout->firstPage = LONG_MAX;
    layout->lastPage = LONG_MIN;
    NSMutableSet<NSNumber *> *columns = [NSMutableSet set], *rows = [NSMutableSet set];
    double height = 0;
    for (NSUInteger p = 0; p < read[0].count; p++) {
        const long page = (long)floor([read[0][p] CGPointValue].x / width);
        layout->firstPage = MIN(layout->firstPage, page);
        layout->lastPage = MAX(layout->lastPage, page);
        height = fmax(height, [read[1][p] CGRectValue].size.height);
        NSArray *centers = read[2][p], *bounds = read[3][p], *names = read[4][p];
        NSMutableArray<NSValue *> *icons = [NSMutableArray array];
        for (NSArray *list in @[centers, bounds, names]) if (![list isKindOfClass:NSArray.class]) names = nil;
        for (NSUInteger i = 0; i < names.count && i < centers.count && i < bounds.count; i++) {
            if (![names[i] isKindOfClass:NSString.class] || ![names[i] containsString:@"IconView"]) continue;
            const CGPoint c = [centers[i] CGPointValue];
            const CGSize size = [bounds[i] CGRectValue].size;
            [icons addObject:[NSValue valueWithCGRect:CGRectMake(c.x - size.width / 2, c.y - size.height / 2, size.width, size.height)]];
            [columns addObject:@(lround(c.x / 8))];
            [rows addObject:@(lround(c.y / 8))];
        }
        pages[@(page)] = cyl_reading_order(icons);
    }

    uint64_t lists = cyl_main(home->folderView, "iconListViews", 0, 0);
    uint64_t first = cyl_main(lists, "firstObject", 0, 0);
    CylGeometry *g = &layout->geometry;
    g->page = CGSizeMake(width, height);
    double screenHeight = home->screenHeight > 0 ? home->screenHeight
                                                 : UIScreen.mainScreen.bounds.size.height;
    g->screen = CGSizeMake(width, fmax(screenHeight, height));
    g->columns = cyl_grid_value(first, "iconColumnsForCurrentOrientation") ?: MAX(1, (long)columns.count);
    g->rows = cyl_grid_value(first, "iconRowsForCurrentOrientation") ?: MAX(1, (long)rows.count);
    g->maxIcons = cyl_grid_value(first, "maximumIconCount") ?: g->columns * g->rows;
    cyl_read_grid(lists, read[0].count, g, pages.allValues);
    return layout->lastPage - layout->firstPage < 64;
}

#pragma mark - Building in SpringBoard

typedef struct {
    uint64_t keep;       // NSMutableArray that owns everything built
    uint64_t cells;      // C_COUNT cells of 8 bytes, then one for arguments
    uint64_t none;       // an empty array
    uint64_t invoke;     // @selector(invoke)
    bool failed;
} CylBuild;

static uint64_t cyl_keep(CylBuild *b, uint64_t obj)
{
    if (b->failed || !r_is_objc_ptr(obj)) { b->failed = true; return 0; }
    cyl_send(b->keep, "addObject:", obj, 0);
    if (!r_last_call_ok()) b->failed = true;
    return obj;
}

static uint64_t cyl_string(CylBuild *b, const char *text)
{
    uint64_t s = r_nsstr_retained(text);
    cyl_keep(b, s);
    if (r_is_objc_ptr(s)) r_release(s);   // `keep` has it
    return s;
}

static uint64_t cyl_cell(const CylBuild *b, int cell) { return b->cells + 8 * (uint64_t)cell; }

static void cyl_argument(CylBuild *b, uint64_t inv, int index, uint64_t value)
{
    if (b->failed) return;
    uint64_t scratch = cyl_cell(b, C_COUNT);
    if (!remote_write64(scratch, value)) { b->failed = true; return; }
    cyl_send(inv, "setArgument:atIndex:", scratch, (uint64_t)index);
    if (!r_last_call_ok()) b->failed = true;
}

// [target sel:a0 ...:a1]. `types` is the method's type encoding. A 0 target is
// filled in from a cell when it runs.
static uint64_t cyl_inv(CylBuild *b, uint64_t target, const char *sel, const char *types, uint64_t a0, uint64_t a1)
{
    if (b->failed) return 0;
    uint64_t ctypes = r_alloc_str(types);
    uint64_t sig = ctypes ? cyl_send(r_class("NSMethodSignature"), "signatureWithObjCTypes:", ctypes, 0) : 0;
    uint64_t inv = r_is_objc_ptr(sig) ? cyl_send(r_class("NSInvocation"), "invocationWithMethodSignature:", sig, 0) : 0;
    if (ctypes) r_free(ctypes);
    if (!cyl_keep(b, inv)) return 0;
    cyl_argument(b, inv, 1, r_sel(sel));
    if (target) cyl_argument(b, inv, 0, target);
    size_t arguments = 0;
    for (const char *c = strchr(types, ':') + 1; *c; c++) arguments += *c != '^';
    if (arguments > 0 && a0) cyl_argument(b, inv, 2, a0);
    if (arguments > 1 && a1) cyl_argument(b, inv, 3, a1);
    return inv;
}

static uint64_t cyl_list(CylBuild *b)
{
    return cyl_keep(b, cyl_send(r_class("NSMutableArray"), "array", 0, 0));
}

static void cyl_add(CylBuild *b, uint64_t list, uint64_t inv)
{
    if (b->failed || !list || !inv) { b->failed = true; return; }
    cyl_send(list, "addObject:", inv, 0);
    if (!r_last_call_ok()) b->failed = true;
}

// Adds `inv` and then a step that copies its result into a cell.
static void cyl_add_result(CylBuild *b, uint64_t list, uint64_t inv, int cell)
{
    cyl_add(b, list, inv);
    cyl_add(b, list, cyl_inv(b, inv, "getReturnValue:", "v@:^v", cyl_cell(b, cell), 0));
}

// Adds a step that sets argument `index` of `inv` from a cell (0 = target).
static void cyl_add_load(CylBuild *b, uint64_t list, uint64_t inv, int index, int cell)
{
    cyl_add(b, list, cyl_inv(b, inv, "setArgument:atIndex:", "v@:^vq", cyl_cell(b, cell), (uint64_t)index));
}

// One invocation that runs a whole list. A 0 list comes from a cell.
static uint64_t cyl_run(CylBuild *b, uint64_t list)
{
    return cyl_inv(b, list, "makeObjectsPerformSelector:", "v@::", b->invoke, 0);
}

static uint64_t cyl_eval(CylBuild *b, NSString *format, uint64_t object)
{
    if (b->failed) return 0;
    uint64_t text = cyl_string(b, format.UTF8String);
    uint64_t expr = cyl_keep(b, cyl_send(r_class("NSExpression"), "expressionWithFormat:argumentArray:", text, b->none));
    return cyl_inv(b, expr, "expressionValueWithObject:context:", "@@:@@", object, 0);
}

// Runs the list the scroll layer keeps under `key`, if `condition` holds there.
static void cyl_add_if(CylBuild *b, uint64_t list, uint64_t layer, NSString *condition, const char *key)
{
    cyl_add_result(b, list, cyl_eval(b, [NSString stringWithFormat:@"TERNARY(%@, %s, cylNone)", condition, key], layer), C_RUN);
    uint64_t run = cyl_run(b, 0);
    cyl_add_load(b, list, run, 0, C_RUN);
    cyl_add(b, list, run);
}

// Smooths the edges of icons that weren't looked at yet: Core Animation draws a
// tilted layer's edges as steps unless the layer allows better, and an icon's
// picture is some layers down. Marks what it changes, for cyl_roughen.
static void cyl_add_smooth(CylBuild *b, uint64_t list, uint64_t layer)
{
    uint64_t key = cyl_string(b, CYL_SMOOTH), one = cyl_keep(b, cyl_number(1)), two = cyl_keep(b, cyl_number(2));
    uint64_t allows = cyl_string(b, "allowsEdgeAntialiasing");
    cyl_add_result(b, list, cyl_eval(b, [NSString stringWithFormat:
        @"SUBQUERY(SUBQUERY(cylPages, $p, $p.sublayers != nil).@unionOfArrays.sublayers, $l, $l.%s == nil)", CYL_SMOOTH], layer), C_LEVEL);
    uint64_t seen = cyl_inv(b, 0, "setValue:forKey:", "v@:@@", one, key);
    cyl_add_load(b, list, seen, 0, C_LEVEL);
    cyl_add(b, list, seen);
    for (int depth = 0; depth < CYL_SMOOTH_DEPTH && !b->failed; depth++) {
        uint64_t rough = cyl_eval(b, @"SUBQUERY(SELF, $l, $l.allowsEdgeAntialiasing == 0)", 0);
        cyl_add_load(b, list, rough, 2, C_LEVEL);
        cyl_add_result(b, list, rough, C_ROUGH);
        const uint64_t set[2] = { cyl_inv(b, 0, "setValue:forKey:", "v@:@@", one, allows),
                                  cyl_inv(b, 0, "setValue:forKey:", "v@:@@", two, key) };
        for (int i = 0; i < 2; i++) { cyl_add_load(b, list, set[i], 0, C_ROUGH); cyl_add(b, list, set[i]); }
        if (depth == CYL_SMOOTH_DEPTH - 1) break;
        uint64_t deeper = cyl_eval(b, @"SUBQUERY(SELF, $l, $l.sublayers != nil).@unionOfArrays.sublayers", 0);
        cyl_add_load(b, list, deeper, 2, C_LEVEL);
        cyl_add_result(b, list, deeper, C_LEVEL);
    }
}

// The baked table, read by SpringBoard from one archive.
static uint64_t cyl_send_table(CylBuild *b, NSDictionary *table)
{
    NSData *plain = [NSKeyedArchiver archivedDataWithRootObject:table requiringSecureCoding:NO error:nil];
    NSData *packed = [plain compressedDataUsingAlgorithm:NSDataCompressionAlgorithmZlib error:nil];
    uint64_t data = packed.length ? cyl_keep(b, cyl_send(r_class("NSMutableData"), "data", 0, 0)) : 0;
    uint64_t buffer = data ? cyl_calloc(CYL_CHUNK) : 0;
    bool ok = buffer != 0;
    for (NSUInteger at = 0; ok && at < packed.length; at += CYL_CHUNK) {
        NSUInteger n = MIN((NSUInteger)CYL_CHUNK, packed.length - at);
        ok = remote_write(buffer, (const uint8_t *)packed.bytes + at, n);
        if (ok) { cyl_send(data, "appendBytes:length:", buffer, n); ok = r_last_call_ok(); }
    }
    if (buffer) r_free(buffer);
    if (!ok) { b->failed = true; return 0; }
    uint64_t raw = cyl_send(data, "decompressedDataUsingAlgorithm:error:", NSDataCompressionAlgorithmZlib, 0);
    if (!r_is_objc_ptr(raw) || cyl_send(raw, "length", 0, 0) != plain.length) { b->failed = true; return 0; }
    uint64_t remote = cyl_keep(b, cyl_send(r_class("NSKeyedUnarchiver"), "unarchiveObjectWithData:", raw, 0));
    if (!remote || cyl_send(remote, "count", 0, 0) != table.count) { b->failed = true; return 0; }
    printf("[CYLINDER] sent %lu animation(s), %lu KB (%lu KB unpacked)\n", (unsigned long)table.count,
           (unsigned long)packed.length / 1024, (unsigned long)plain.length / 1024);
    return remote;
}

#pragma mark - Install / remove

// Keeps the icons of every page built, also those off screen. The array this
// returns has one assertion per page and is owned by the caller; the pages only
// know them weakly. 0 if a page doesn't take one.
static uint64_t cyl_show_all_icons(const CylHome *home)
{
    uint64_t shown = cyl_send(r_class("NSMutableArray"), "new", 0, 0);
    uint64_t reason = r_nsstr_retained("Cyanide Cylinder");
    uint64_t lists = cyl_main(home->folderView, "iconListViews", 0, 0);
    const uint64_t count = cyl_send(lists, "count", 0, 0);
    bool ok = r_is_objc_ptr(shown) && r_is_objc_ptr(reason) && count > 0 && count <= 64;
    for (uint64_t i = 0; ok && i < count; i++) {
        uint64_t list = cyl_send(lists, "objectAtIndex:", i, 0);
        ok = r_responds(list, "requireAllIconsShownForReason:");
        uint64_t assertion = ok ? cyl_main(list, "requireAllIconsShownForReason:", reason, 0) : 0;
        ok = ok && r_is_objc_ptr(assertion) && r_responds(assertion, "invalidate");
        if (ok) { cyl_send(shown, "addObject:", assertion, 0); ok = r_last_call_ok(); }
    }
    if (r_is_objc_ptr(reason)) r_release(reason);
    if (ok) return shown;
    if (r_is_objc_ptr(shown)) {
        cyl_main(shown, "makeObjectsPerformSelector:", r_sel("invalidate"), 0);
        r_release(shown);
    }
    return 0;
}

// Back to only the columns on screen.
static void cyl_show_usual_icons(const CylHome *home, uint64_t shown)
{
    cyl_main(shown, "makeObjectsPerformSelector:", r_sel("invalidate"), 0);
    cyl_main(home->folderView, "updateVisibleColumnRange", 0, 0);
}

static uint64_t cyl_filtered(uint64_t array, const char *condition)
{
    uint64_t format = r_nsstr_retained(condition);
    uint64_t predicate = r_is_objc_ptr(format) ? cyl_send(r_class("NSPredicate"), "predicateWithFormat:argumentArray:", format, 0) : 0;
    uint64_t found = r_is_objc_ptr(predicate) ? cyl_main(array, "filteredArrayUsingPredicate:", predicate, 0) : 0;
    if (r_is_objc_ptr(format)) r_release(format);
    return found;
}

// Undoes cyl_add_smooth. An icon that has left its page since keeps its smooth
// edges, which don't show.
static void cyl_roughen(uint64_t icons)
{
    uint64_t path = r_nsstr_retained("@unionOfArrays.sublayers"), zero = cyl_number(0);
    for (int depth = 0; depth < CYL_SMOOTH_DEPTH && r_is_objc_ptr(icons) && r_is_objc_ptr(path); depth++) {
        uint64_t changed = cyl_filtered(icons, CYL_SMOOTH " == 2");
        if (r_is_objc_ptr(changed)) cyl_set(changed, "allowsEdgeAntialiasing", zero);
        cyl_set(icons, CYL_SMOOTH, 0);
        uint64_t parents = cyl_filtered(icons, "sublayers != nil");
        icons = r_is_objc_ptr(parents) ? cyl_main(parents, "valueForKeyPath:", path, 0) : 0;
    }
    if (r_is_objc_ptr(path)) r_release(path);
}

static bool cyl_remove(const CylHome *home)
{
    uint64_t state = cyl_get(home->layer, CYL_STATE);
    if (!state) return true;
    uint64_t item[S_COUNT];
    if (cyl_send(state, "count", 0, 0) != S_COUNT || !r_last_call_ok()) return false;
    for (int i = 0; i < S_COUNT; i++) item[i] = cyl_send(state, "objectAtIndex:", (uint64_t)i, 0);

    // First stop everything that could still run.
    uint64_t center = cyl_send(r_class("NSNotificationCenter"), "defaultCenter", 0, 0);
    bool ok = true;
    for (int i = S_WAKE; i <= S_SETTLE; i++) {
        cyl_main(center, "removeObserver:", item[i], 0);
        ok = ok && r_last_main_ok();
    }
    cyl_main(item[S_LINK], "setEnabled:", 0, 0);
    ok = ok && r_last_main_ok();
    // Waiting for the end of a swipe first: it would order the tidying.
    const uint64_t waiting[] = { item[S_FINISH], item[S_TIDY] };
    for (int i = 0; i < 2; i++) {
        if (!waiting[i]) continue;
        cyl_main(r_class("NSObject"), "cancelPreviousPerformRequestsWithTarget:", waiting[i], 0);
        ok = ok && r_last_main_ok();
    }
    if (!ok) return false;

    uint64_t name = r_nsstr_retained(CYL_ANIM);
    uint64_t remove = r_sel("removeAnimationForKey:");
    uint64_t zero = cyl_number(0), one = cyl_number(1);
    uint64_t pages = cyl_get(home->layer, "cylPages");
    if (pages) {
        ok = cyl_set(pages, "timeOffset", zero) && cyl_set(pages, "speed", one);
        cyl_main(pages, "makeObjectsPerformSelector:withObject:", remove, name);
        cyl_set(pages, CYL_KEY, 0);
        uint64_t path = r_nsstr_retained("@unionOfArrays.sublayers");
        uint64_t icons = cyl_main(pages, "valueForKeyPath:", path, 0);
        if (r_is_objc_ptr(icons)) {
            cyl_main(icons, "makeObjectsPerformSelector:withObject:", remove, name);
            cyl_set(icons, CYL_KEY, 0);
            if (item[S_TIDY]) cyl_roughen(icons);
        }
        if (r_is_objc_ptr(path)) r_release(path);
    }
    if (r_is_objc_ptr(name)) r_release(name);
    cyl_show_usual_icons(home, item[S_SHOWN]);

    static const char *const keys[] = { "cylTable", "cylPages", "cylTodo", "cylLoop", "cylStart", "cylStop", "cylNone", "cylOn", CYL_STATE };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) ok = cyl_set(home->layer, keys[i], 0) && ok;
    return ok;
}

// Runs `inv` after `delay`, in the run loop's default mode: never while a finger
// is down or a page still moves after a swipe.
static uint64_t cyl_later(CylBuild *b, uint64_t inv, double delay)
{
    uint64_t later = cyl_inv(b, inv, "performSelector:withObject:afterDelay:", "v@::@d", b->invoke, 0);
    uint64_t bits;
    memcpy(&bits, &delay, sizeof(bits));
    cyl_argument(b, later, 4, bits);
    return later;
}

static uint64_t cyl_not_yet(CylBuild *b, uint64_t inv)
{
    return cyl_inv(b, r_class("NSObject"), "cancelPreviousPerformRequestsWithTarget:", "v@:@", inv, 0);
}

// The invocation lists. Fills wake, start and settle, bind, tidy and finish.
static void cyl_build_lists(CylBuild *b, const CylHome *home, uint64_t table, uint64_t link, uint64_t tick,
                            uint64_t tickSet, double width, bool perIcon, bool tilts, uint64_t out[3],
                            uint64_t *bind, uint64_t *tidy, uint64_t *finish)
{
    const uint64_t layer = home->layer;
    uint64_t valueForKeyPath = 0;
    uint64_t offsetKey = cyl_string(b, "timeOffset"), speedKey = cyl_string(b, "speed");
    uint64_t boundKey = cyl_string(b, CYL_KEY), animName = cyl_string(b, CYL_ANIM);
    uint64_t todoKey = cyl_string(b, "cylTodo");

    // --- loop: bind the next layer that needs it; nothing once they run out ---
    uint64_t step = cyl_list(b);
    uint64_t next = cyl_inv(b, 0, "nextObject", "@@:", 0, 0);
    cyl_add_result(b, step, next, C_LAYER);
    uint64_t key = cyl_eval(b, [NSString stringWithFormat:@"TERNARY(SELF != nil, %@, nil)",
                                cyl_key_format(@"", width, perIcon)], 0);
    cyl_add_load(b, step, key, 2, C_LAYER);
    cyl_add_result(b, step, key, C_KEY);
    uint64_t lookup = cyl_inv(b, table, "objectForKey:", "@@:@", 0, 0);
    cyl_add_load(b, step, lookup, 2, C_KEY);
    cyl_add_result(b, step, lookup, C_ANIM);
    uint64_t add = cyl_inv(b, 0, "addAnimation:forKey:", "v@:@@", 0, animName);
    cyl_add_load(b, step, add, 0, C_LAYER);
    cyl_add_load(b, step, add, 2, C_ANIM);
    cyl_add(b, step, add);
    uint64_t mark = cyl_inv(b, 0, "setValue:forKey:", "v@:@@", 0, boundKey);
    cyl_add_load(b, step, mark, 0, C_LAYER);
    cyl_add_load(b, step, mark, 2, C_KEY);
    cyl_add(b, step, mark);
    uint64_t many = step;
    for (int i = 0; i < CYL_LOOP_DOUBLINGS && !b->failed; i++)
        many = cyl_keep(b, cyl_send(many, "arrayByAddingObjectsFromArray:", many, 0));
    uint64_t loop = cyl_list(b);
    uint64_t enumerate = cyl_inv(b, 0, "objectEnumerator", "@@:", 0, 0);
    cyl_add_load(b, loop, enumerate, 0, C_TODO);
    cyl_add_result(b, loop, enumerate, C_ENUM);
    cyl_add_load(b, loop, next, 0, C_ENUM);
    cyl_add(b, loop, cyl_run(b, many));

    // --- bind: which layers are new or have moved; usually none ---
    // The first list looks at every page, the second only at those a swipe can
    // reach from here: this one and its neighbours.
    uint64_t binds[2];
    NSString *k = cyl_key_format(@"$l.", width, perIcon);
    NSString *near = [NSString stringWithFormat:
        @" AND $p.position.x > bounds.origin.x - %.6f AND $p.position.x < bounds.origin.x + %.6f", 1.1 * width, 2.1 * width];
    uint64_t keepTodo = cyl_inv(b, layer, "setValue:forKey:", "v@:@@", 0, todoKey);
    for (int i = 0; i < 2; i++) {
        uint64_t bindList = cyl_list(b);
        NSString *all = !perIcon ? @"cylPages" : [NSString stringWithFormat:
            @"SUBQUERY(cylPages, $p, $p.sublayers != nil%@).@unionOfArrays.sublayers", i ? near : @""];
        uint64_t find = cyl_eval(b, [NSString stringWithFormat:
            @"SUBQUERY(%@, $l, ($l.%s != %@ OR FUNCTION($l, 'animationForKey:', '%s') == nil) AND FUNCTION(cylTable, 'objectForKey:', %@) != nil)",
            all, CYL_KEY, k, CYL_ANIM, k], layer);
        cyl_add_result(b, bindList, find, C_TODO);
        cyl_add_load(b, bindList, keepTodo, 2, C_TODO);
        cyl_add(b, bindList, keepTodo);
        // Not @count: inside an expression it doesn't evaluate on an array.
        cyl_add_if(b, bindList, layer, @"cylTodo != cylNone", "cylLoop");
        binds[i] = cyl_run(b, bindList);
    }
    *bind = binds[0];

    // --- tidy ---
    uint64_t tidyList = cyl_list(b);
    cyl_add(b, tidyList, binds[0]);
    if (tilts) cyl_add_smooth(b, tidyList, layer);
    *tidy = cyl_run(b, tidyList);
    uint64_t later = cyl_later(b, *tidy, CYL_TIDY_DELAY), notYet = cyl_not_yet(b, *tidy);

    // --- start ---
    uint64_t start = cyl_list(b);
    valueForKeyPath = cyl_inv(b, home->folderView, "valueForKeyPath:", "@@:@", cyl_string(b, "iconListViews.layer"), 0);
    cyl_add_result(b, start, valueForKeyPath, C_PAGES);
    uint64_t keepPages = cyl_inv(b, layer, "setValue:forKey:", "v@:@@", 0, cyl_string(b, "cylPages"));
    cyl_add_load(b, start, keepPages, 2, C_PAGES);
    cyl_add(b, start, keepPages);
    // The layer keeps its old array when the new one is equal, so go on with
    // the one it has; the other is freed after this event.
    cyl_add_result(b, start, cyl_inv(b, layer, "valueForKey:", "@@:@", cyl_string(b, "cylPages"), 0), C_PAGES);
    uint64_t freeze = cyl_inv(b, 0, "setValue:forKey:", "v@:@@", cyl_keep(b, cyl_number(0)), speedKey);
    uint64_t past = cyl_inv(b, 0, "setValue:forKey:", "v@:@@", cyl_keep(b, cyl_number(CYL_REST_TIME)), offsetKey);
    uint64_t go = cyl_inv(b, 0, "setValue:forKey:", "v@:@@", cyl_keep(b, cyl_number(1)), speedKey);
    cyl_add_load(b, start, tickSet, 0, C_PAGES);
    cyl_add_load(b, start, freeze, 0, C_PAGES);
    cyl_add_load(b, start, past, 0, C_PAGES);
    cyl_add_load(b, start, go, 0, C_PAGES);
    cyl_add(b, start, notYet);
    cyl_add(b, start, binds[1]);
    cyl_add(b, start, tick);
    cyl_add(b, start, freeze);
    cyl_add(b, start, cyl_inv(b, link, "setEnabled:", "v@:B", 1, 0));
    uint64_t onKey = cyl_string(b, "cylOn");
    cyl_add(b, start, cyl_inv(b, layer, "setValue:forKey:", "v@:@@", cyl_keep(b, cyl_number(1)), onKey));

    // --- stop ---
    uint64_t stop = cyl_list(b);
    cyl_add(b, stop, past);
    cyl_add(b, stop, go);
    cyl_add(b, stop, cyl_inv(b, link, "setEnabled:", "v@:B", 0, 0));
    cyl_add(b, stop, cyl_inv(b, layer, "setValue:forKey:", "v@:@@", cyl_keep(b, cyl_number(0)), onKey));
    cyl_add(b, stop, later);

    // --- what the notifications run ---
    // Baked for this width; another one (a rotated screen) gets no effect.
    NSString *fits = [NSString stringWithFormat:@"bounds.#size.width > %.6f AND bounds.#size.width < %.6f", width - 0.5, width + 0.5];
    // A swipe is announced twice when it starts and up to three times when it
    // ends; only the first of each has work to do.
    uint64_t wake = cyl_list(b), wakeOnce = cyl_list(b), settle = cyl_list(b), over = cyl_list(b);
    cyl_add_if(b, wake, layer, fits, "cylStart");
    cyl_add_if(b, wakeOnce, layer, [fits stringByAppendingString:@" AND cylOn != 1"], "cylStart");
    NSString *onPage = [NSString stringWithFormat:
        @"cylOn == 1 AND ((bounds.origin.x / %.6f - floor:(bounds.origin.x / %.6f)) < 0.001 OR (bounds.origin.x / %.6f - floor:(bounds.origin.x / %.6f)) > 0.999)",
        width, width, width, width];
    cyl_add_if(b, over, layer, onPage, "cylStop");
    *finish = cyl_run(b, over);
    cyl_add(b, settle, cyl_not_yet(b, *finish));
    cyl_add(b, settle, cyl_later(b, *finish, CYL_SETTLE_DELAY));
    out[0] = cyl_run(b, wake);
    out[1] = cyl_run(b, wakeOnce);   // for notifications of any sender
    out[2] = cyl_run(b, settle);

    const struct { const char *key; uint64_t value; } kept[] = {
        { "cylNone", b->none }, { "cylTable", table }, { "cylLoop", loop }, { "cylStart", start }, { "cylStop", stop },
    };
    for (size_t i = 0; i < sizeof(kept) / sizeof(kept[0]) && !b->failed; i++)
        if (!cyl_set(layer, kept[i].key, kept[i].value)) b->failed = true;
}

static bool cyl_invoke(uint64_t inv)
{
    cyl_main(inv, "invoke", 0, 0);
    return r_last_main_ok();
}

static bool cyl_install(const CylHome *home, NSDictionary *table, double width, bool perIcon, bool tilts, uint64_t shown)
{
    CylBuild build = {0}, *b = &build;
    uint64_t linkClass = r_class("UIUpdateLink"), phaseClass = r_class("UIUpdateActionPhase");
    if (!r_is_objc_ptr(linkClass) || !r_responds(linkClass, "updateLinkForView:") ||
        !r_responds(phaseClass, "beforeCATransactionCommit")) return false;
    b->keep = cyl_send(r_class("NSMutableArray"), "new", 0, 0);
    b->cells = cyl_calloc(8 * (C_COUNT + 1));
    b->invoke = r_sel("invoke");
    if (!r_is_objc_ptr(b->keep) || !b->cells || !b->invoke) return false;
    b->none = cyl_keep(b, cyl_send(r_class("NSArray"), "array", 0, 0));
    uint64_t remoteTable = cyl_send_table(b, table);

    // --- tick: timeOffset of the pages = the scroll offset ---
    uint64_t tickList = cyl_list(b);
    uint64_t offset = cyl_inv(b, home->layer, "valueForKeyPath:", "@@:@", cyl_string(b, "bounds.origin.x"), 0);
    uint64_t tickSet = cyl_inv(b, 0, "setValue:forKey:", "v@:@@", 0, cyl_string(b, "timeOffset"));
    cyl_add_result(b, tickList, offset, C_X);
    cyl_add_load(b, tickList, tickSet, 2, C_X);
    cyl_add(b, tickList, tickSet);
    uint64_t tick = cyl_run(b, tickList);

    uint64_t link = b->failed ? 0 : cyl_keep(b, cyl_main(linkClass, "updateLinkForView:", home->scrollView, 0));
    uint64_t phase = cyl_main(phaseClass, "beforeCATransactionCommit", 0, 0);
    if (b->failed || !r_is_objc_ptr(phase)) { r_release(b->keep); return false; }
    cyl_main(link, "setEnabled:", 0, 0);
    r_msg2_main(link, "addActionToPhase:target:selector:", phase, tick, b->invoke, 0);
    if (!r_last_main_ok()) b->failed = true;
    // Only after it has an action, or UIKit raises.
    cyl_main(link, "setRequiresContinuousUpdates:", 1, 0);

    uint64_t runs[3] = {0}, bind = 0, tidy = 0, finish = 0;
    cyl_build_lists(b, home, remoteTable, link, tick, tickSet, width, perIcon, tilts, runs, &bind, &tidy, &finish);

    uint64_t state = b->failed ? 0 : cyl_send(r_class("NSMutableArray"), "new", 0, 0);
    if (!r_is_objc_ptr(state)) b->failed = true;
    if (b->failed) {
        log_user("[CYLINDER] SpringBoard didn't accept the animations. Nothing changed.\n");
        static const char *const keys[] = { "cylTable", "cylLoop", "cylStart", "cylStop", "cylNone" };
        for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) cyl_set(home->layer, keys[i], 0);
        r_release(b->keep);
        return false;
    }
    const uint64_t items[S_COUNT] = {
        [S_KEEP] = b->keep, [S_WAKE] = runs[0], [S_START] = runs[1], [S_SETTLE] = runs[2],
        [S_LINK] = link, [S_SHOWN] = shown, [S_TIDY] = tidy,
        [S_FINISH] = finish,
    };
    for (int i = 0; i < S_COUNT; i++) cyl_send(state, "addObject:", items[i], 0);
    bool ok = cyl_send(state, "count", 0, 0) == S_COUNT && cyl_set(home->layer, CYL_STATE, state);
    r_release(state);     // the scroll layer has it, and it has `keep`
    r_release(b->keep);
    if (!ok) return false;

    // Bind everything now, so the first swipe has nothing to do.
    ok = cyl_invoke(runs[0]);
    for (int i = 0; ok && i < 16; i++) {
        ok = cyl_invoke(bind);
        uint64_t todo = cyl_get(home->layer, "cylTodo");
        if (cyl_send(todo, "count", 0, 0) == 0) break;
    }
    ok = ok && cyl_invoke(tidy) && cyl_invoke(finish);

    const struct { const char *name; uint64_t run, object; } events[] = {
        { "_UIScrollViewWillBeginDraggingNotification",      runs[0], home->scrollView },
        // Page turns nobody dragged. Sent by the folder controller, so for any
        // folder; for another one these change nothing on the home screen.
        { "SBFolderControllerWillBeginScrollingNotification", runs[1], 0 },
        { "SBFolderControllerDidEndScrollingNotification",    runs[2], 0 },
        { "_UIScrollViewDidEndDraggingNotification",          runs[2], home->scrollView },
        { "_UIScrollViewDidEndDeceleratingNotification",      runs[2], home->scrollView },
        { "_UIScrollViewAnimationEndedNotification",          runs[2], home->scrollView },
    };
    uint64_t center = cyl_send(r_class("NSNotificationCenter"), "defaultCenter", 0, 0);
    for (size_t i = 0; ok && i < sizeof(events) / sizeof(events[0]); i++) {
        uint64_t name = r_nsstr_retained(events[i].name);
        r_msg2_main(center, "addObserver:selector:name:object:", events[i].run, b->invoke, name, events[i].object);
        ok = r_last_main_ok();
        if (r_is_objc_ptr(name)) r_release(name);
    }
    if (!ok) cyl_remove(home);
    return ok;
}

static bool cyl_apply_home(NSArray<NSString *> *effects, const CylHome *home)
{
    if (!cyl_remove(home)) {
        log_user("[CYLINDER] The previous effect couldn't be removed. Respring, then run again.\n");
        return false;
    }

    // Build the icons of every page before their places are read.
    uint64_t shown = cyl_show_all_icons(home);
    if (!shown) {
        log_user("[CYLINDER] This iOS version doesn't keep every page's icons ready. Nothing changed.\n");
        return false;
    }
    uint64_t lists = cyl_main(home->folderView, "iconListViews", 0, 0);
    cyl_main(lists, "makeObjectsPerformSelector:", r_sel("layoutIconsIfNeeded"), 0);

    CylLayout layout;
    NSMutableDictionary<NSNumber *, NSArray<NSValue *> *> *pages = [NSMutableDictionary dictionary];
    bool ok = r_last_main_ok() && cyl_read_layout(home, &layout, pages);
    if (!ok) log_user("[CYLINDER] The home screen's layout could not be read. Nothing changed.\n");
    if (ok) {
        const CylGeometry g = layout.geometry;
        printf("[CYLINDER] pages %ld-%ld, %.1f x %.1f, grid %ld x %ld\n", layout.firstPage, layout.lastPage,
               g.page.width, g.page.height, g.columns, g.rows);
        if (g.cellPitch.height > 0)
            printf("[CYLINDER] first cell at %.1f, %.1f, next ones %.1f and %.1f further\n", g.firstCell.x, g.firstCell.y,
                   g.cellPitch.width, g.cellPitch.height);
        bool perIcon = false, tilts = false;
        NSString *problem = nil;
        NSDictionary *table = cyl_bake(effects, layout, pages, &perIcon, &tilts, &problem);
        if (table.count == 0 || table.count > CYL_MAX_ANIMATIONS) {
            if (problem) printf("[CYLINDER] %s\n", problem.UTF8String);
            log_user("[CYLINDER] %s\n", table.count ? "Too many icons for this effect; pick one that moves whole pages, like Cube."
                                     : problem ? "This effect doesn't work with your home screen; pick another one."
                                               : "This effect has nothing to move here; pick another one.");
            ok = false;
        } else {
            ok = cyl_install(home, table, g.page.width, perIcon, tilts, shown);
        }
    }
    // Installed, the state on the scroll view's layer has them.
    if (!ok) cyl_show_usual_icons(home, shown);
    r_release(shown);
    return ok;
}

bool cylinder_apply_in_session(NSString *setting)
{
    NSArray<NSString *> *effects = cyl_chosen(setting);
    CylHome homes[8];
    int count = cyl_find_homes(homes, 8);
    if (count == 0) {
        log_user("[CYLINDER] The home screen could not be found on this iOS build. Nothing changed.\n");
        return false;
    }

    int applied = 0;
    for (int i = 0; i < count; i++) {
        if (cyl_apply_home(effects, &homes[i])) applied++;
    }
    if (applied == 0) return false;
    if (applied < count) {
        log_user("[CYLINDER] The effect was not taken by every home screen. Try again, or respring first.\n");
    }
    log_user("[CYLINDER] %s is on. Swipe between home screen pages.\n", cylinder_effect_summary(setting).UTF8String);
    return true;
}

bool cylinder_stop_in_session(void)
{
    CylHome homes[8];
    int count = cyl_find_homes(homes, 8);
    if (count == 0) return false;
    bool had = false, ok = true;
    for (int i = 0; i < count; i++) {
        had = had || cyl_get(homes[i].layer, CYL_STATE) != 0;
        if (!cyl_remove(&homes[i])) ok = false;
    }
    if (!ok) log_user("[CYLINDER] The effect couldn't be removed cleanly; a respring clears it.\n");
    else if (had) log_user("[CYLINDER] Pages scroll normally again.\n");
    return ok;
}

void cylinder_forget_remote_state(void)
{
    // Nothing is cached in Cyanide; the state lives on SpringBoard's own layer.
}
