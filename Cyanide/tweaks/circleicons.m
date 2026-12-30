//
//  circleicons.m
//  Cyanide
//
//  See circleicons.h.
//
//  SpringBoard draws an icon with its corners already cut, so a smaller shape
//  only needs the image view's layer to clip: cornerRadius = width / 2. The icon
//  view also has the radius an app shrinks to when it closes; without it the
//  icon would land with its usual shape and turn round a moment later.
//
//  SpringBoard drops the icons of pages that are off screen and builds new ones
//  when they return, which would be square again. The assertion Cylinder uses
//  keeps them. It hangs off the home screen's scroll view layer, so it is found
//  again after Cyanide restarts and goes away with SpringBoard.
//
//  Checked against SpringBoardHome of iOS 18.5 (22F77).
//

#import "circleicons.h"
#import "cylinder_home.h"
#import "remote_objc.h"
#import "sb_walk.h"
#import "themer.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <Foundation/Foundation.h>
#import <math.h>
#import <stdio.h>

#define CIRCLE_STATE "cyanideCircles"

typedef struct { double width, height, scale, cornerRadius; } CircleIconInfo;   // SBIconImageInfo

// The shape an app opens from and closes to. iOS 18's own radius is 0.225 of
// the width too. Only how that looks depends on it, so a failure is no error.
static void circle_zoom_shape(uint64_t owner, double fraction)
{
    CircleIconInfo info = {0};
    if (!r_msg2_main_struct_ret(owner, "iconImageInfo", &info, sizeof(info),
                                NULL, 0, NULL, 0, NULL, 0, NULL, 0)) return;
    if (!(info.width >= 20 && info.width <= 200 && info.scale >= 1 && info.scale <= 4)) return;
    if (fabs(info.cornerRadius - info.width * fraction) < 0.01) return;
    info.cornerRadius = info.width * fraction;
    r_msg2_main_raw(owner, "setIconImageInfo:", &info, sizeof(info), NULL, 0, NULL, 0, NULL, 0);
}

// Adds the image views of a page's (or the Dock's) app and folder icons, and
// SnowBoard Lite's pictures on top of them. Widgets keep their shape.
static void circle_collect(uint64_t list, bool round, uint64_t images, uint64_t pictures)
{
    const double zoom = round ? 0.5 : THEMER_CORNER;
    // Icon views take it from here again after a folder was open or icons were edited.
    uint64_t layout = r_responds(list, "layout") ? cyl_main(list, "layout", 0, 0) : 0;
    uint64_t settings = r_responds(layout, "layoutConfiguration") ? cyl_main(layout, "layoutConfiguration", 0, 0) : 0;
    if (r_responds(settings, "iconImageInfo") && r_responds(settings, "setIconImageInfo:"))
        circle_zoom_shape(settings, zoom);

    int canZoom = -1;
    uint64_t iconViewClass = r_class("SBIconView"), pictureClass = r_class("UIImageView");
    uint64_t views = cyl_main(list, "subviews", 0, 0);
    uint64_t count = cyl_send(views, "count", 0, 0);
    for (uint64_t i = 0; i < count && i < 200; i++) {
        uint64_t view = cyl_send(views, "objectAtIndex:", i, 0);
        if (!(cyl_send(view, "isKindOfClass:", iconViewClass, 0) & 0xff)) continue;
        uint64_t icon = cyl_main(view, "icon", 0, 0);
        if (!r_is_objc_ptr(icon) || (cyl_main(icon, "isWidgetIcon", 0, 0) & 0xff)) continue;
        uint64_t image = cyl_main(view, "_iconImageView", 0, 0);
        if (!r_is_objc_ptr(image)) continue;
        cyl_send(images, "addObject:", image, 0);
        if (canZoom < 0) canZoom = r_responds(view, "iconImageInfo") && r_responds(view, "setIconImageInfo:");
        if (canZoom) circle_zoom_shape(view, zoom);

        const uint64_t parents[] = { view, image };
        for (int p = 0; p < 2; p++) {
            uint64_t children = cyl_main(parents[p], "subviews", 0, 0);
            uint64_t n = cyl_send(children, "count", 0, 0);
            for (uint64_t c = 0; c < n && c < 16; c++) {
                uint64_t child = cyl_send(children, "objectAtIndex:", c, 0);
                if (cyl_send(child, "isMemberOfClass:", pictureClass, 0) & 0xff)
                    cyl_send(pictures, "addObject:", child, 0);
            }
        }
    }
}

// Clips the layers to `fraction` of their width; 0 stops clipping.
static bool circle_shape(uint64_t layers, double fraction)
{
    if (cyl_send(layers, "count", 0, 0) == 0) return true;
    bool ok = true;
    if (fraction > 0) {
        // Usually one width for the pages and one for the Dock.
        uint64_t path = r_nsstr_retained("@distinctUnionOfObjects.bounds.size.width");
        uint64_t widths = r_is_objc_ptr(path) ? cyl_main(layers, "valueForKeyPath:", path, 0) : 0;
        if (r_is_objc_ptr(path)) r_release(path);
        uint64_t count = cyl_send(widths, "count", 0, 0);
        ok = count > 0;
        for (uint64_t i = 0; ok && i < count; i++) {
            double width = 0;
            uint64_t text = cyl_send(cyl_send(widths, "objectAtIndex:", i, 0), "stringValue", 0, 0);
            uint64_t utf8 = cyl_send(text, "UTF8String", 0, 0);
            char number[40] = {0};
            if (utf8 && remote_read(utf8, number, sizeof(number) - 1)) width = atof(number);
            if (width < 20 || width > 200) continue;
            char condition[96];     // SIZE is a word of the predicate language
            snprintf(condition, sizeof(condition), "bounds.#size.width > %.3f AND bounds.#size.width < %.3f",
                     width - 0.01, width + 0.01);
            ok = cyl_set(cyl_filtered(layers, condition), "cornerRadius", cyl_number(width * fraction));
        }
    } else {
        ok = cyl_set(layers, "cornerRadius", cyl_number(0));
    }
    // kCACornerCurveCircular, kCACornerCurveContinuous: UIKit's own is the latter.
    uint64_t curve = r_nsstr_retained(fraction == 0.5 ? "circular" : "continuous");
    ok = cyl_set(layers, "cornerCurve", curve) && ok;
    if (r_is_objc_ptr(curve)) r_release(curve);
    return cyl_set(layers, "masksToBounds", cyl_number(fraction > 0)) && ok;
}

static uint64_t circle_new_array(void)
{
    return cyl_send(r_class("NSMutableArray"), "new", 0, 0);
}

// Every icon of this home screen: round, or back to its usual shape.
static bool circle_all(const CylHome *home, bool round, uint64_t *icons)
{
    uint64_t images = circle_new_array(), pictures = circle_new_array();
    uint64_t lists = cyl_main(home->folderView, "iconListViews", 0, 0);
    uint64_t count = cyl_send(lists, "count", 0, 0);
    for (uint64_t i = 0; i < count && i < 64; i++)
        circle_collect(cyl_send(lists, "objectAtIndex:", i, 0), round, images, pictures);
    uint64_t ownDock = r_responds(home->folderView, "dockListView") ? cyl_main(home->folderView, "dockListView", 0, 0) : 0;
    if (r_is_objc_ptr(ownDock)) circle_collect(ownDock, round, images, pictures);

    // The Dock of iPads, and of iPad Dock, is in a window of its own and doesn't
    // say it is one. Its suggested apps are a subclass: they come and go, so
    // they keep their shape.
    uint64_t floating = r_class("SBFloatingDockIconListView"), docks[32];
    int dockCount = r_is_objc_ptr(floating) ? sb_collect_views_in_windows_main(floating, docks, 32) : 0;
    for (int i = 0; i < dockCount; i++)
        if (docks[i] != ownDock && (cyl_send(docks[i], "isMemberOfClass:", floating, 0) & 0xff))
            circle_collect(docks[i], round, images, pictures);

    *icons = cyl_send(images, "count", 0, 0);
    // A picture without rounded corners isn't SnowBoard Lite's.
    uint64_t covers = cyl_filtered(cyl_get(pictures, "layer"), "cornerRadius > 0 AND masksToBounds == 1");
    bool ok = *icons > 0;
    if (round) {
        ok = ok && circle_shape(cyl_get(images, "layer"), 0.5) && circle_shape(covers, 0.5);
    } else if (ok) {
        // SnowBoard Lite has SpringBoard draw square images and cuts the corners itself.
        uint64_t themed = cyl_filtered(images, "showsSquareCorners == 1");
        uint64_t usual = cyl_filtered(images, "showsSquareCorners == 0");
        ok = circle_shape(cyl_get(usual, "layer"), 0) &&
             circle_shape(cyl_get(themed, "layer"), THEMER_CORNER) && circle_shape(covers, THEMER_CORNER);
    }
    if (r_is_objc_ptr(images)) r_release(images);
    if (r_is_objc_ptr(pictures)) r_release(pictures);
    return ok;
}

bool circleicons_apply_in_session(void)
{
    CylHome homes[8];
    int count = cyl_find_homes(homes, 8), applied = 0;
    uint64_t total = 0;
    for (int i = 0; i < count; i++) {
        const CylHome *home = &homes[i];
        // The new assertions first, so no page loses its icons in between.
        uint64_t before = cyl_get(home->layer, CIRCLE_STATE);
        uint64_t shown = cyl_show_all_icons(home, "Cyanide Circle Icons");
        if (!shown) continue;
        uint64_t lists = cyl_main(home->folderView, "iconListViews", 0, 0);
        cyl_main(lists, "makeObjectsPerformSelector:", r_sel("layoutIconsIfNeeded"), 0);

        uint64_t icons = 0;
        bool ok = circle_all(home, true, &icons);
        if (ok) {
            if (before) cyl_main(before, "makeObjectsPerformSelector:", r_sel("invalidate"), 0);
            ok = cyl_set(home->layer, CIRCLE_STATE, shown);
        }
        if (ok) {
            applied++;
            total += icons;
        } else {
            circle_all(home, false, &icons);
            cyl_set(home->layer, CIRCLE_STATE, 0);
            cyl_show_usual_icons(home, shown);
        }
        r_release(shown);
    }
    if (applied == 0) {
        log_user("[CIRCLES] The home screen's icons could not be changed on this iOS build.\n");
        return false;
    }
    log_user("[CIRCLES] %llu icons are round.\n", (unsigned long long)total);
    return applied == count;
}

bool circleicons_stop_in_session(void)
{
    CylHome homes[8];
    int count = cyl_find_homes(homes, 8);
    bool ok = count > 0;
    for (int i = 0; i < count; i++) {
        uint64_t shown = cyl_get(homes[i].layer, CIRCLE_STATE), icons = 0;
        if (!shown) continue;
        if (!circle_all(&homes[i], false, &icons)) { ok = false; continue; }
        cyl_show_usual_icons(&homes[i], shown);
        ok = cyl_set(homes[i].layer, CIRCLE_STATE, 0) && ok;
        log_user("[CIRCLES] Icons have their usual shape again.\n");
    }
    if (count > 0 && !ok) log_user("[CIRCLES] Some icons may still be round; a respring clears it.\n");
    return ok;
}
