//
//  sbcustomizer.m
//

#import <Foundation/Foundation.h>
#import "sbcustomizer.h"
#import "remote_objc.h"
#import "../TaskRop/RemoteCall.h"
#import <stdio.h>
#import <string.h>
#import <unistd.h>
#import "../LogTextView.h"

static int clamp(int v, int lo, int hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static uint64_t try_msg0(uint64_t obj, const char *selName)
{
    if (!r_is_objc_ptr(obj) || !r_responds(obj, selName)) return 0;
    return r_msg2(obj, selName, 0, 0, 0, 0);
}

static uint64_t retain_remote_object(uint64_t obj)
{
    if (!r_is_objc_ptr(obj)) return 0;
    uint64_t retained = r_dlsym_call(
        R_TIMEOUT, "CFRetain", obj, 0, 0, 0, 0, 0, 0, 0);
    return r_is_objc_ptr(retained) ? retained : 0;
}

static void release_remote_object(uint64_t obj)
{
    if (!r_is_objc_ptr(obj)) return;
    r_dlsym_call(R_TIMEOUT, "CFRelease", obj, 0, 0, 0, 0, 0, 0, 0);
}

static void disable_list_autofit(uint64_t listView, const char *tag)
{
    if (!r_is_objc_ptr(listView) || !r_responds(listView, "setAutomaticallyAdjustsLayoutMetricsToFit:")) return;
    r_msg2(listView, "setAutomaticallyAdjustsLayoutMetricsToFit:", 0, 0, 0, 0);
    printf("[SBC] v3: %s autoFit=NO\n", tag);
}

static uint64_t list_view_model(uint64_t listView)
{
    uint64_t model = try_msg0(listView, "model");
    if (!model) model = try_msg0(listView, "iconListModel");
    if (!model) model = try_msg0(listView, "displayedModel");
    return model;
}

static bool patch_list_model_grid(uint64_t listView, const char *tag, int cols, int rows)
{
    if (!r_is_objc_ptr(listView)) return false;

    uint64_t model = list_view_model(listView);
    if (!r_is_objc_ptr(model) || !r_responds(model, "gridSize")) {
        printf("[SBC] v3: %s missing grid model\n", tag);
        return false;
    }

    uint64_t newGrid = (((uint64_t)rows & 0xffffULL) << 16) | ((uint64_t)cols & 0xffffULL);
    uint64_t oldGrid = r_msg2(model, "gridSize", 0, 0, 0, 0);
    if (!r_last_call_ok()) return false;
    oldGrid &= 0xffffffffULL;

    if (r_responds(model, "setGridSize:")) {
        r_msg2(model, "setGridSize:", newGrid, 0, 0, 0);
    } else if (r_responds(model, "changeGridSize:options:")) {
        r_msg2(model, "changeGridSize:options:", newGrid, 0, 0, 0);
    } else {
        printf("[SBC] v3: %s model lacks grid setter\n", tag);
        return false;
    }
    if (!r_last_call_ok()) return false;

    uint64_t afterGrid = r_msg2(model, "gridSize", 0, 0, 0, 0);
    if (!r_last_call_ok()) return false;
    afterGrid &= 0xffffffffULL;
    printf("[SBC] v3: %s model gridSize 0x%llx -> 0x%llx\n", tag, oldGrid, afterGrid);
    return afterGrid == newGrid;
}

// True when at least one lever verifiably took the new size: the model's grid
// (read back) or the layout configuration's column count (call completed).
static bool patch_dock(uint64_t iconCtrl, int dockIcons)
{
    bool modelOK = false, cfgOK = false;
    uint64_t mgr = try_msg0(iconCtrl, "iconManager");
    if (!mgr) { printf("[SBC] dock: nil iconManager\n"); return false; }

    uint64_t dock = try_msg0(mgr, "dockListView");
    if (!dock) dock = try_msg0(iconCtrl, "dockListView");
    if (!dock) { printf("[SBC] dock: nil dockListView\n"); return false; }
    disable_list_autofit(dock, "dockListView");

    uint64_t model = try_msg0(dock, "model");
    if (!model) model = try_msg0(dock, "iconListModel");
    if (!model) model = try_msg0(dock, "displayedModel");
    if (model && r_responds(model, "gridSize") && r_responds(model, "setGridSize:")) {
        uint64_t oldGrid = r_msg2(model, "gridSize", 0, 0, 0, 0) & 0xffffffffULL;
        if (r_last_call_ok()) {
            uint64_t newGrid = (oldGrid & 0xffff0000ULL) | (uint64_t)dockIcons;
            r_msg2(model, "setGridSize:", newGrid, 0, 0, 0);
            uint64_t afterGrid = r_last_call_ok() ? r_msg2(model, "gridSize", 0, 0, 0, 0) & 0xffffffffULL : 0;
            modelOK = r_last_call_ok() && afterGrid == newGrid;
            printf("[SBC] dock: gridSize 0x%llx -> 0x%llx%s\n", oldGrid, afterGrid,
                   modelOK ? "" : " (NOT verified)");
        }
    }

    uint64_t layout = try_msg0(dock, "layout");
    if (layout) {
        uint64_t cfg = try_msg0(layout, "layoutConfiguration");
        if (cfg && r_responds(cfg, "setNumberOfPortraitColumns:")) {
            r_msg2(cfg, "setNumberOfPortraitColumns:", (uint64_t)dockIcons, 0, 0, 0);
            cfgOK = r_last_call_ok();
            printf("[SBC] dock: portraitColumns -> %d%s\n", dockIcons, cfgOK ? "" : " (reply lost)");
        }
    }

    if (r_responds(dock, "setNeedsLayout")) {
        uint64_t selSetNeedsLayout = r_sel("setNeedsLayout");
        r_perform_main(dock, selSetNeedsLayout, 0, false);
    }
    if (!modelOK && !cfgOK) printf("[SBC] dock: no lever took the new size\n");
    return modelOK || cfgOK;
}

// Icon arrays are transient: changing a grid or moving an icon can replace
// them between two RemoteCall messages. Return an explicitly retained array
// so a following count/objectAtIndex: cannot target a deallocated instance.
static uint64_t model_icons_retained(uint64_t model)
{
    uint64_t stableModel = retain_remote_object(model);
    if (!stableModel) return 0;
    uint64_t icons = try_msg0(stableModel, "icons");
    if (!icons) icons = try_msg0(stableModel, "allIcons");
    if (!icons) icons = try_msg0(stableModel, "visibleIcons");
    if (!icons) icons = try_msg0(stableModel, "displayedIcons");
    uint64_t retainedIcons = retain_remote_object(icons);
    release_remote_object(stableModel);
    return retainedIcons;
}

static bool icon_matches_bundle(uint64_t icon, const char *bundleID)
{
    if (!r_is_objc_ptr(icon) || !bundleID || !bundleID[0]) return false;

    // Only use the known-safe SBApplication bundle path. Some legacy icon
    // identifier getters advertise Objective-C-looking return values but
    // actually return private payloads; probing those with
    // respondsToSelector: can terminate SpringBoard with a PAC exception.
    if (!r_responds(icon, "application")) return false;
    uint64_t app = r_msg2(icon, "application", 0, 0, 0, 0);
    if (!r_is_objc_ptr(app) || !r_responds(app, "bundleIdentifier")) return false;
    uint64_t value = r_msg2(app, "bundleIdentifier", 0, 0, 0, 0);
    char actual[192] = {0};
    return r_is_objc_ptr(value) &&
           r_read_nsstring(value, actual, sizeof(actual)) &&
           strcmp(actual, bundleID) == 0;
}

static uint64_t find_icon_in_array_by_bundle(uint64_t icons, uint64_t listView,
                                             const char *bundleID,
                                             uint64_t *indexOut)
{
    if (!r_is_objc_ptr(icons) || !r_responds(icons, "count") ||
        !r_responds(icons, "objectAtIndex:")) return 0;
    uint64_t count = r_msg2_main(icons, "count", 0, 0, 0, 0);
    if (!r_last_main_ok()) return 0;
    uint64_t limit = count < 256 ? count : 256;
    const char *viewSels[] = {
        "displayedIconViewForIcon:",
        "iconViewForIcon:",
        "_iconViewForIcon:",
        NULL,
    };
    // Whether listView implements each selector is the same for every icon;
    // probe each one at most once per search (-1 = not probed yet).
    int viewSelOK[3] = { -1, -1, -1 };
    for (uint64_t i = 0; i < limit; i++) {
        uint64_t candidate = r_msg2_main(icons, "objectAtIndex:", i, 0, 0, 0);
        bool matched = icon_matches_bundle(candidate, bundleID);
        if (!matched && r_is_objc_ptr(listView)) {
            for (int s = 0; viewSels[s] && !matched; s++) {
                if (viewSelOK[s] < 0)
                    viewSelOK[s] = r_responds_main(listView, viewSels[s]) ? 1 : 0;
                if (!viewSelOK[s]) continue;
                uint64_t iconView = r_msg2_main(
                    listView, viewSels[s], candidate, 0, 0, 0);
                uint64_t displayedIcon = try_msg0(iconView, "icon");
                matched = icon_matches_bundle(displayedIcon, bundleID);
            }
        }
        if (!matched) continue;
        if (indexOut) *indexOut = i;
        return candidate;
    }
    return 0;
}

// SBIconListModel exposes the same mutation selectors on every page model, so
// re-probing them per icon move (r_responds is a remote round trip) re-learns a
// class-wide fact ~5 times per move. Cache the resolved selector for the
// duration of an arrange. gIconCapsCached gates the cache to the arrange path,
// which touches a single model class; the dock path -- which mixes page and dock
// models -- leaves it off and keeps probing per call, so a cached selector is
// never sent to a model of a different class that may not implement it.
static bool gIconCapsCached = false;
static int gRemoveSel = -1;   // 0 removeIcon:, 1 removeIconAtIndex:, 2 unsupported
static int gInsertSel = -1;   // 0 insertIcon:atIndex:, 1 addIcon:, 2 unsupported

static void reset_icon_mutation_caps(void) { gRemoveSel = -1; gInsertSel = -1; }

static int remove_sel_for(uint64_t model)
{
    if (gIconCapsCached && gRemoveSel >= 0) return gRemoveSel;
    int sel = r_responds(model, "removeIcon:") ? 0
            : r_responds(model, "removeIconAtIndex:") ? 1 : 2;
    if (gIconCapsCached) gRemoveSel = sel;
    return sel;
}

static int insert_sel_for(uint64_t model)
{
    if (gIconCapsCached && gInsertSel >= 0) return gInsertSel;
    int sel = r_responds(model, "insertIcon:atIndex:") ? 0
            : r_responds(model, "addIcon:") ? 1 : 2;
    if (gIconCapsCached) gInsertSel = sel;
    return sel;
}

static bool model_can_remove(uint64_t model)
{
    return remove_sel_for(model) != 2;
}

static bool model_can_insert(uint64_t model)
{
    return insert_sel_for(model) != 2;
}

static bool remove_icon_from_model(uint64_t model, uint64_t index, uint64_t icon)
{
    int sel = remove_sel_for(model);
    if (sel == 2) return false;
    if (sel == 0) {
        r_msg2_main(model, "removeIcon:", icon, 0, 0, 0);
    } else {
        r_msg2_main(model, "removeIconAtIndex:", index, 0, 0, 0);
    }
    // false = the main-thread call didn't complete; it may or may not have run.
    return r_last_main_ok();
}

static bool insert_icon_into_model(uint64_t model, uint64_t index, uint64_t icon)
{
    int sel = insert_sel_for(model);
    if (sel == 2) return false;
    if (sel == 0) {
        r_msg2_main(model, "insertIcon:atIndex:", icon, index, 0, 0);
    } else {
        r_msg2_main(model, "addIcon:", icon, 0, 0, 0);
    }
    // false = the main-thread call didn't complete; it may or may not have run.
    return r_last_main_ok();
}

static uint64_t icon_array_count(uint64_t model);

static bool auto_add_app_to_dock(uint64_t iconCtrl, int dockIcons, const char *bundleID)
{
    if (!bundleID || !bundleID[0]) {
        printf("[SBC:DOCKAPP] no bundle identifier selected\n");
        return false;
    }

    uint64_t mgr = try_msg0(iconCtrl, "iconManager");
    uint64_t dockView = try_msg0(mgr, "dockListView");
    if (!dockView) dockView = try_msg0(iconCtrl, "dockListView");
    uint64_t dockModel = list_view_model(dockView);
    if (!r_is_objc_ptr(dockModel)) {
        printf("[SBC:DOCKAPP] dock model unavailable\n");
        return false;
    }

    uint64_t iconModel = try_msg0(mgr, "iconModel");
    if (!iconModel) iconModel = try_msg0(iconCtrl, "model");
    if (!iconModel) iconModel = try_msg0(iconCtrl, "iconModel");
    if (!r_is_objc_ptr(iconModel) ||
        !r_responds(iconModel, "applicationIconForBundleIdentifier:")) {
        printf("[SBC:DOCKAPP] application icon lookup unavailable\n");
        return false;
    }

    uint64_t bundle = r_nsstr_retained(bundleID);
    uint64_t icon = bundle
        ? r_msg2_main(iconModel, "applicationIconForBundleIdentifier:", bundle, 0, 0, 0)
        : 0;
    release_remote_object(bundle);
    if (!r_is_objc_ptr(icon)) {
        // The configured dock app simply isn't installed on this device. That is
        // not a failure of the home-screen customization — there's just nothing to
        // move. Returning false here marked the whole SBCustomizer apply as failed
        // (ok = arrangeOK && dockAppOK), which showed a spurious "pending change"
        // on devices without that app (e.g. iOS 17 test devices without Watusi).
        printf("[SBC:DOCKAPP] app not installed bundle=%s — skipping (not a failure)\n", bundleID);
        return true;
    }

    uint64_t dockIconsArray = model_icons_retained(dockModel);
    uint64_t dockMatchIndex = 0;
    uint64_t dockMatch = find_icon_in_array_by_bundle(
        dockIconsArray, dockView, bundleID, &dockMatchIndex);
    if (r_is_objc_ptr(dockMatch)) {
        release_remote_object(dockIconsArray);
        printf("[SBC:DOCKAPP] already in dock bundle=%s\n", bundleID);
        return true;
    }
    uint64_t dockCount = r_is_objc_ptr(dockIconsArray)
        ? r_msg2_main(dockIconsArray, "count", 0, 0, 0, 0) : 0;
    release_remote_object(dockIconsArray);
    if (dockCount >= (uint64_t)dockIcons) {
        printf("[SBC:DOCKAPP] dock full count=%llu capacity=%d bundle=%s\n",
               dockCount, dockIcons, bundleID);
        return false;
    }

    uint64_t rootFolder = try_msg0(mgr, "rootFolderController");
    uint64_t sourceModel = 0;
    uint64_t sourceIndex = 0;
    uint64_t sourcePage = UINT64_MAX;
    if (r_is_objc_ptr(rootFolder) &&
        r_responds(rootFolder, "iconListViewCount") &&
        r_responds(rootFolder, "iconListViewAtIndex:")) {
        uint64_t pages = r_msg2_main(rootFolder, "iconListViewCount", 0, 0, 0, 0);
        uint64_t limit = pages < 64 ? pages : 64;
        for (uint64_t i = 0; i < limit; i++) {
            uint64_t listView = r_msg2_main(rootFolder, "iconListViewAtIndex:", i, 0, 0, 0);
            uint64_t candidate = list_view_model(listView);
            uint64_t icons = model_icons_retained(candidate);
            uint64_t matched = find_icon_in_array_by_bundle(
                icons, listView, bundleID, &sourceIndex);
            if (!r_is_objc_ptr(matched)) {
                release_remote_object(icons);
                continue;
            }
            uint64_t retainedIcon = retain_remote_object(matched);
            uint64_t retainedModel = retain_remote_object(candidate);
            release_remote_object(icons);
            if (!retainedIcon || !retainedModel) {
                release_remote_object(retainedIcon);
                release_remote_object(retainedModel);
                continue;
            }
            icon = retainedIcon;
            sourceModel = retainedModel;
            sourcePage = i;
            break;
        }
    }
    if (!r_is_objc_ptr(sourceModel)) {
        printf("[SBC:DOCKAPP] top-level source not found; refusing duplicate insertion bundle=%s\n",
               bundleID);
        return false;
    }

    bool canRemove = model_can_remove(sourceModel);
    bool canInsert = model_can_insert(dockModel);
    if (!canRemove || !canInsert) {
        printf("[SBC:DOCKAPP] mutation selectors unavailable remove=%d insert=%d\n",
               canRemove, canInsert);
        release_remote_object(sourceModel);
        release_remote_object(icon);
        return false;
    }

    uint64_t sourceCountBefore = icon_array_count(sourceModel);
    bool removalConfirmed = remove_icon_from_model(sourceModel, sourceIndex, icon);
    release_remote_object(sourceModel);

    // Removing an icon can rebuild every list model. Reacquire the Dock
    // model before inserting instead of messaging the pre-removal pointer.
    // The removal's own reply proves nothing — a lost reply can mean the
    // removal still ran, and treating that as "nothing moved" would leave
    // the icon detached from every page until the next respring. The page
    // count is authoritative.
    mgr = try_msg0(iconCtrl, "iconManager");
    rootFolder = try_msg0(mgr, "rootFolderController");
    uint64_t sourceCountAfter = UINT64_MAX;
    for (int attempt = 0; attempt < 5; attempt++) {
        uint64_t sourceView = r_msg2_main(
            rootFolder, "iconListViewAtIndex:", sourcePage, 0, 0, 0);
        sourceCountAfter = icon_array_count(list_view_model(sourceView));
        if (sourceCountBefore != UINT64_MAX &&
            (sourceCountAfter + 1 == sourceCountBefore ||
             (!removalConfirmed && sourceCountAfter == sourceCountBefore))) break;
        usleep(5000);
        mgr = try_msg0(iconCtrl, "iconManager");
        rootFolder = try_msg0(mgr, "rootFolderController");
    }
    if (sourceCountBefore == UINT64_MAX || sourceCountAfter == UINT64_MAX ||
        (sourceCountAfter + 1 != sourceCountBefore && sourceCountAfter != sourceCountBefore)) {
        printf("[SBC:DOCKAPP] page[%llu] removal count mismatch %llu -> %llu; aborting Dock insert\n",
               sourcePage, sourceCountBefore, sourceCountAfter);
        release_remote_object(icon);
        return false;
    }
    if (sourceCountAfter == sourceCountBefore) {
        // The removal verifiably did not run: nothing moved, clean stop.
        printf("[SBC:DOCKAPP] source removal %s — not moving bundle=%s\n",
               removalConfirmed ? "confirmed but the count never dropped"
                                : "reply lost and the removal did not run",
               bundleID);
        release_remote_object(icon);
        return false;
    }
    if (!removalConfirmed)
        printf("[SBC:DOCKAPP] removal reply lost but the removal ran; continuing\n");

    dockView = try_msg0(mgr, "dockListView");
    if (!dockView) dockView = try_msg0(iconCtrl, "dockListView");
    dockModel = list_view_model(dockView);
    // The verification below is authoritative: a failed status doesn't mean
    // the insert didn't run, and restoring an icon that did land duplicates it.
    insert_icon_into_model(dockModel, dockCount, icon);
    bool inserted = true;
    mgr = try_msg0(iconCtrl, "iconManager");
    dockView = try_msg0(mgr, "dockListView");
    dockModel = list_view_model(dockView);
    uint64_t verifyIcons = model_icons_retained(dockModel);
    inserted = inserted && r_is_objc_ptr(find_icon_in_array_by_bundle(
        verifyIcons, dockView, bundleID, NULL)) &&
        icon_array_count(dockModel) == dockCount + 1;
    release_remote_object(verifyIcons);
    if (!inserted) {
        printf("[SBC:DOCKAPP] insertion failed; restoring page[%llu]\n", sourcePage);
        // The restore insert's reply proves nothing either (a lost reply can
        // mean it ran), so the page count is authoritative: retry only while
        // the icon is verifiably absent — never a blind re-insert that could
        // duplicate it. Without this, one lost reply here strands the icon
        // outside every model until the next respring.
        bool restored = false;
        for (int attempt = 0; attempt < 3 && !restored; attempt++) {
            rootFolder = try_msg0(mgr, "rootFolderController");
            uint64_t restoreView = r_msg2_main(
                rootFolder, "iconListViewAtIndex:", sourcePage, 0, 0, 0);
            insert_icon_into_model(list_view_model(restoreView), sourceIndex, icon);
            uint64_t restoreCount = UINT64_MAX;
            for (int settle = 0; settle < 5; settle++) {
                mgr = try_msg0(iconCtrl, "iconManager");
                rootFolder = try_msg0(mgr, "rootFolderController");
                restoreView = r_msg2_main(
                    rootFolder, "iconListViewAtIndex:", sourcePage, 0, 0, 0);
                restoreCount = icon_array_count(list_view_model(restoreView));
                if (restoreCount == sourceCountBefore) { restored = true; break; }
                usleep(5000);
            }
            if (restored) break;
            if (restoreCount == UINT64_MAX) break;   // can't verify: a blind retry could duplicate
            printf("[SBC:DOCKAPP] restore attempt %d unconfirmed (count %llu != %llu); retrying\n",
                   attempt + 1, restoreCount, sourceCountBefore);
        }
        if (!restored)
            printf("[SBC:DOCKAPP] RESTORE FAILED bundle=%s — the icon may be missing until the next respring\n",
                   bundleID);
        release_remote_object(icon);
        return false;
    }

    if (r_responds(dockView, "setNeedsLayout")) {
        r_perform_main(dockView, r_sel("setNeedsLayout"), 0, false);
    }
    release_remote_object(icon);
    printf("[SBC:DOCKAPP] moved bundle=%s to dock index=%llu\n", bundleID, dockCount);
    return true;
}

// Hide the app-name labels on iOS 17. The layout configs expose no label toggle
// there (issue #7: the provider-level setShowsLabels: works on iOS 18 but is a
// no-op on 17); the lever is per icon view — SBIconView responds to
// -setLabelHidden:. Called after the grid/arrange so moved or rebuilt views are
// covered, and from the Hide Labels live loop.
//
// Same fast path as the HSSCALE icon resize: only -subviews is fetched on the
// main thread (a worker-thread view walk PAC-crashes SpringBoard); the retained
// snapshot is read on the worker thread, and the mutation is one prebuilt
// -setLabelHidden: invocation retargeted per view plus a direct
// performSelectorOnMainThread: of -_updateLabel. ~5 round trips per icon
// instead of ~5 main-thread hops (~115).
static int set_icon_views_label_hidden(uint64_t listView, uint64_t wantHidden,
                                       uint64_t *invHidden, int *changed)
{
    uint64_t clsIconView = r_class("SBIconView");
    uint64_t selIsHidden = r_sel("isLabelHidden");
    uint64_t selUpdate   = r_sel("_updateLabel");
    if (!r_is_objc_ptr(listView) || !clsIconView) return 0;

    uint64_t subs = r_msg2_main_retained(listView, "subviews");
    if (!subs) return 0;
    uint64_t views[512];
    int n = r_array_items_of_class(subs, clsIconView, views, 512);
    for (int i = 0; i < n; i++) {
        uint64_t v = views[i];
        // BOOL return: only the low byte is defined.
        if ((r_msg(v, selIsHidden, 0, 0, 0, 0) & 0xff) == wantHidden) continue;   // already right
        if (!*invHidden) {
            uint8_t arg = wantHidden ? 1 : 0;
            *invHidden = r_invocation_retained(v, "setLabelHidden:", &arg, sizeof(arg));
            if (!*invHidden) break;
        }
        // Count (and refresh) only views whose setLabelHidden: verifiably ran.
        if (!r_invocation_invoke_main(*invHidden, v)) continue;
        r_perform_main(v, selUpdate, 0, true);
        (*changed)++;
    }
    r_release(subs);
    return n;
}

static int hide_home_icon_labels(uint64_t iconCtrl)
{
    uint64_t mgr = try_msg0(iconCtrl, "iconManager");
    uint64_t rootFolder = try_msg0(mgr, "rootFolderController");
    if (!r_is_objc_ptr(rootFolder) ||
        !r_responds(rootFolder, "iconListViewCount") ||
        !r_responds(rootFolder, "iconListViewAtIndex:")) {
        printf("[SBC] labels: no list-view accessors\n");
        return 0;
    }
    if (!r_class("SBIconView") || !r_sel("setLabelHidden:")) {
        printf("[SBC] labels: SBIconView/setLabelHidden: missing\n");
        return 0;
    }

    uint64_t pages = r_msg2_main(rootFolder, "iconListViewCount", 0, 0, 0, 0);
    if (pages > 64) pages = 64;
    int hidden = 0;
    uint64_t invHidden = 0;
    for (uint64_t p = 0; p < pages; p++) {
        uint64_t lv = r_msg2_main(rootFolder, "iconListViewAtIndex:", p, 0, 0, 0);
        set_icon_views_label_hidden(lv, 1, &invHidden, &hidden);
    }
    r_release(invHidden);
    if (hidden) printf("[SBC] labels: hid %d icon view(s)\n", hidden);
    return hidden;
}

// Public entry point: resolve the icon controller and hide labels. Called as the
// LAST home-screen step (after HSSCALE's relayout) so our own relayout can't undo
// it. Returns the number of icon views hidden.
int sbcustomizer_hide_home_labels_in_session(void)
{
    uint64_t cls = r_class("SBIconController");
    uint64_t iconCtrl = cls ? r_msg2(cls, "sharedInstance", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(iconCtrl)) { printf("[SBC] labels: no SBIconController\n"); return 0; }
    return hide_home_icon_labels(iconCtrl);
}

// Durable iOS 17 Hide Labels: instead of chasing per-view setLabelHidden: with a
// live loop, repoint -[SBIconView _shouldShowLabel] at -[NSObject isProxy] (which
// returns NO) via a remote method_setImplementation. Every icon view then computes
// "no label" at build time — including off-screen pages when they are lazily
// rebuilt on a swipe — so labels stay hidden across swipes and lock/unlock with no
// polling and no keep-alive. method_setImplementation runs inside SpringBoard so it
// signs the new IMP (PAC) itself, and isProxy is a real in-image function, so there
// is no gadget to hunt or pointer to forge. The original IMP is saved so the toggle
// can restore it (a respring also clears it). Same technique as the iOS 17 App
// Library disable (ds_force_method_zero in darksword_tweaks.m).
// The genuine original -[SBIconView _shouldShowLabel] IMP, captured when WE install
// the hook, so an explicit toggle-off can put it back. Only valid within the same
// SpringBoard session that installed it; a respring makes it stale, so it is dropped
// as soon as we observe the hook is no longer live (see the hook-active check).
static uint64_t g_labels_shouldshow_old_imp = 0;

// The mirror of the hide hook, for Dock Labels on iOS 17.
//
// -[NSObject isProxy] returns NO and -[NSProxy isProxy] returns YES: a
// documented pair of real in-image functions with the same signature, so the
// same method_setImplementation trick points _shouldShowLabel at either answer
// with no gadget to hunt and no pointer to forge. SpringBoard signs the IMP
// (PAC) itself, as it does for the NO direction above.
//
// Both directions write the SAME method, so Hide Labels and Dock Labels cannot
// both hold it on iOS 17. The caller checks that; this just resolves.
static int labels_resolve_show_hook(uint64_t *methodOut, uint64_t *trueIMPOut)
{
    uint64_t clsIconView   = r_class("SBIconView");
    uint64_t selShouldShow = r_sel("_shouldShowLabel");
    uint64_t NSProxy       = r_class("NSProxy");
    uint64_t selTrue       = r_sel("isProxy");   // -[NSProxy isProxy] => YES
    if (!r_is_objc_ptr(clsIconView) || !selShouldShow ||
        !r_is_objc_ptr(NSProxy) || !selTrue) return 0;
    uint64_t method = r_dlsym_call(R_TIMEOUT, "class_getInstanceMethod",
                                   clsIconView, selShouldShow, 0, 0, 0, 0, 0, 0);
    uint64_t trueMethod = r_dlsym_call(R_TIMEOUT, "class_getInstanceMethod",
                                       NSProxy, selTrue, 0, 0, 0, 0, 0, 0);
    uint64_t trueIMP = trueMethod
        ? r_dlsym_call(R_TIMEOUT, "method_getImplementation",
                       trueMethod, 0, 0, 0, 0, 0, 0, 0)
        : 0;
    if (!method || !trueIMP) return 0;

    // Sanity: NSProxy's isProxy must be a DIFFERENT function from NSObject's,
    // or we would be installing the NO answer while believing it is YES.
    uint64_t NSObject = r_class("NSObject");
    uint64_t falseMethod = NSObject
        ? r_dlsym_call(R_TIMEOUT, "class_getInstanceMethod",
                       NSObject, selTrue, 0, 0, 0, 0, 0, 0)
        : 0;
    uint64_t falseIMP = falseMethod
        ? r_dlsym_call(R_TIMEOUT, "method_getImplementation",
                       falseMethod, 0, 0, 0, 0, 0, 0, 0)
        : 0;
    if (falseIMP && falseIMP == trueIMP) {
        printf("[SBC] dock labels: NSProxy/NSObject isProxy share an IMP; refusing to hook\n");
        return 0;
    }

    if (methodOut)  *methodOut = method;
    if (trueIMPOut) *trueIMPOut = trueIMP;
    return 1;
}

// Install the YES answer. Only called once the probe has shown that this dock
// icon's _shouldShowLabel really does answer NO -- that is the condition where
// this is the right lever, and the only one where it is worth rewriting a
// method table inside SpringBoard.
int sbcustomizer_swizzle_labels_shown(void)
{
    uint64_t method = 0, trueIMP = 0;
    if (!labels_resolve_show_hook(&method, &trueIMP)) {
        printf("[SBC] dock labels: show hook unavailable (no session or selector missing)\n");
        return 0;
    }
    // Same idempotence rule as the hide hook: never rewrite a live method table
    // that already holds our IMP. Re-writing it (and flushing the cache) while
    // SpringBoard animates icons can branch through a half-updated IMP.
    uint64_t curIMP = r_dlsym_call(R_TIMEOUT, "method_getImplementation",
                                   method, 0, 0, 0, 0, 0, 0, 0);
    if (curIMP == trueIMP) {
        printf("[SBC] dock labels: _shouldShowLabel already forced YES; leaving as-is\n");
        return 1;
    }
    uint64_t oldIMP = r_dlsym_call(R_TIMEOUT, "method_setImplementation",
                                   method, trueIMP, 0, 0, 0, 0, 0, 0);
    if (oldIMP && oldIMP != trueIMP) g_labels_shouldshow_old_imp = oldIMP;
    printf("[SBC] dock labels: swizzled SBIconView._shouldShowLabel -> YES oldIMP=0x%llx\n",
           oldIMP);
    return oldIMP != 0;
}

// Resolve the pieces once. Returns 0 (and leaves outs untouched) if unavailable
// (e.g. no live SpringBoard session yet).
static int labels_resolve_hook(uint64_t *methodOut, uint64_t *falseIMPOut)
{
    uint64_t clsIconView  = r_class("SBIconView");
    uint64_t selShouldShow = r_sel("_shouldShowLabel");
    uint64_t NSObject     = r_class("NSObject");
    uint64_t selFalse     = r_sel("isProxy");   // -(BOOL)isProxy => NO
    if (!r_is_objc_ptr(clsIconView) || !selShouldShow ||
        !r_is_objc_ptr(NSObject) || !selFalse) return 0;
    uint64_t method = r_dlsym_call(R_TIMEOUT, "class_getInstanceMethod",
                                   clsIconView, selShouldShow, 0, 0, 0, 0, 0, 0);
    uint64_t falseMethod = r_dlsym_call(R_TIMEOUT, "class_getInstanceMethod",
                                        NSObject, selFalse, 0, 0, 0, 0, 0, 0);
    uint64_t falseIMP = falseMethod
        ? r_dlsym_call(R_TIMEOUT, "method_getImplementation",
                       falseMethod, 0, 0, 0, 0, 0, 0, 0)
        : 0;
    if (!method || !falseIMP) return 0;
    if (methodOut)   *methodOut = method;
    if (falseIMPOut) *falseIMPOut = falseIMP;
    return 1;
}

// Authoritative: read SpringBoard's LIVE _shouldShowLabel IMP and compare it to
// isProxy's. This is the truth (the hook lives in SpringBoard's method table, not in
// our process), so it correctly reports "gone" after a respring even though our
// process is still running. Needs a live session; returns 0 if it can't check.
int sbcustomizer_home_labels_hook_active(void)
{
    uint64_t method = 0, falseIMP = 0;
    if (!labels_resolve_hook(&method, &falseIMP)) return 0;
    uint64_t curIMP = r_dlsym_call(R_TIMEOUT, "method_getImplementation",
                                   method, 0, 0, 0, 0, 0, 0, 0);
    int active = (curIMP && curIMP == falseIMP) ? 1 : 0;
    // If the hook is gone (respring), any saved "original" is from a dead session
    // and must not be used to restore — drop it.
    if (!active) g_labels_shouldshow_old_imp = 0;
    return active;
}

// Drop our saved-original record WITHOUT touching SpringBoard. Used when the session
// died; the hook (if any) stays in SpringBoard and is re-detected authoritatively.
void sbcustomizer_forget_home_labels_hook_state(void)
{
    g_labels_shouldshow_old_imp = 0;
}

int sbcustomizer_swizzle_home_labels_hidden(void)
{
    uint64_t method = 0, falseIMP = 0;
    if (!labels_resolve_hook(&method, &falseIMP)) {
        printf("[SBC] labels: hook unavailable (no session or selector missing)\n");
        return 0;
    }
    // Idempotent against the LIVE method table: if _shouldShowLabel already points at
    // our NO-IMP, do NOT rewrite it. Re-writing the table (with its cache flush) while
    // SpringBoard animates icons races with concurrent objc_msgSend on its worker
    // threads and can branch through a half-updated IMP -> crash. So we only ever
    // write when the hook is genuinely absent (first apply, or after a respring).
    uint64_t curIMP = r_dlsym_call(R_TIMEOUT, "method_getImplementation",
                                   method, 0, 0, 0, 0, 0, 0, 0);
    if (curIMP == falseIMP) {
        printf("[SBC] labels: _shouldShowLabel already hooked; leaving as-is\n");
        return 1;
    }
    uint64_t oldIMP = r_dlsym_call(R_TIMEOUT, "method_setImplementation",
                                   method, falseIMP, 0, 0, 0, 0, 0, 0);
    if (oldIMP && oldIMP != falseIMP) g_labels_shouldshow_old_imp = oldIMP;
    printf("[SBC] labels: swizzled SBIconView._shouldShowLabel -> NO oldIMP=0x%llx\n",
           oldIMP);
    return oldIMP != 0;
}

int sbcustomizer_restore_home_labels(void)
{
    if (!g_labels_shouldshow_old_imp) return 0;   // nothing we can safely restore
    uint64_t method = 0, falseIMP = 0;
    if (!labels_resolve_hook(&method, &falseIMP)) return 0;
    // Only restore if OUR hook is still the current IMP; otherwise a respring already
    // cleared it and the saved pointer is stale. Either direction counts: Hide Labels
    // installs the NO answer and Dock Labels the YES one, both over this same method.
    uint64_t trueIMP = 0, showMethod = 0;
    (void)labels_resolve_show_hook(&showMethod, &trueIMP);
    uint64_t curIMP = r_dlsym_call(R_TIMEOUT, "method_getImplementation",
                                   method, 0, 0, 0, 0, 0, 0, 0);
    if (curIMP != falseIMP && !(trueIMP && curIMP == trueIMP)) {
        g_labels_shouldshow_old_imp = 0;
        return 0;
    }
    r_dlsym_call(R_TIMEOUT, "method_setImplementation",
                 method, g_labels_shouldshow_old_imp, 0, 0, 0, 0, 0, 0);
    printf("[SBC] labels: restored SBIconView._shouldShowLabel\n");
    g_labels_shouldshow_old_imp = 0;
    return 1;
}

// Cheap identity of the currently-shown home-screen page (its SBIconListView
// pointer). The live loop polls this every tick and only does the full label
// walk when it changes (a swipe), so it can poll fast without hammering.
uint64_t sbcustomizer_current_page_token(void)
{
    uint64_t cls = r_class("SBIconController");
    uint64_t iconCtrl = cls ? r_msg2(cls, "sharedInstance", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(iconCtrl)) return 0;
    uint64_t mgr = try_msg0(iconCtrl, "iconManager");
    uint64_t rootFolder = try_msg0(mgr, "rootFolderController");
    if (!r_is_objc_ptr(rootFolder) || !r_responds_main(rootFolder, "currentIconListView"))
        return 0;
    return r_msg2_main(rootFolder, "currentIconListView", 0, 0, 0, 0);
}

static int patch_homescreen_list_models_v3(uint64_t mgr, int cols, int rows)
{
    uint64_t rootFolder = try_msg0(mgr, "rootFolderController");
    if (!r_is_objc_ptr(rootFolder)) {
        printf("[SBC] v3: nil rootFolderController\n");
        return 0;
    }

    int touched = 0;
    if (r_responds(rootFolder, "iconListViewCount") &&
        r_responds(rootFolder, "iconListViewAtIndex:")) {
        uint64_t count = r_msg2(rootFolder, "iconListViewCount", 0, 0, 0, 0);
        uint64_t limit = count < 64 ? count : 64;
        printf("[SBC] v3: iconListViewCount=%llu\n", count);
        for (uint64_t i = 0; i < limit; i++) {
            uint64_t listView = r_msg2(rootFolder, "iconListViewAtIndex:", i, 0, 0, 0);
            if (!r_is_objc_ptr(listView)) continue;

            char tag[32];
            snprintf(tag, sizeof(tag), "page[%llu]", i);
            disable_list_autofit(listView, tag);
            if (patch_list_model_grid(listView, tag, cols, rows)) touched++;
        }
    } else if (r_responds(rootFolder, "currentIconListView")) {
        uint64_t current = r_msg2(rootFolder, "currentIconListView", 0, 0, 0, 0);
        disable_list_autofit(current, "currentIconListView");
        if (patch_list_model_grid(current, "currentIconListView", cols, rows)) touched++;
    } else {
        printf("[SBC] v3: no list-view accessor path\n");
    }

    uint64_t dockListView = try_msg0(mgr, "dockListView");
    if (r_is_objc_ptr(dockListView)) {
        disable_list_autofit(dockListView, "dockListView");
    }

    printf("[SBC] v3: patched home list models=%d\n", touched);
    return touched;
}

// iOS 18: force the icon-label switch off for a given icon location via the list
// layout provider. The home screen (SBIconLocationRoot) is handled inline in
// patch_homescreen_grid; each OTHER location (notably folders) has its own layout
// configuration, so the root setShowsLabels: does not reach it — that is why Hide
// Labels left folder icons labelled. Safe no-op if the location, config, or
// selector is absent (and on iOS 17, where setShowsLabels: is a no-op — the
// process-wide _shouldShowLabel swizzle already covers folder icons there).
static bool set_shows_labels_for_location(uint64_t provider, const char *locName, bool shows)
{
    if (!provider || !locName) return false;
    uint64_t loc = r_cfstr(locName);
    if (!loc || !r_responds(provider, "layoutForIconLocation:")) return false;
    uint64_t layout = r_msg2(provider, "layoutForIconLocation:", loc, 0, 0, 0);
    if (!layout) { printf("[SBC] labels: no layout for %s\n", locName); return false; }
    uint64_t cfg = try_msg0(layout, "layoutConfiguration");
    if (!r_is_objc_ptr(cfg) || !r_responds(cfg, "setShowsLabels:")) {
        printf("[SBC] labels: %s cfg lacks setShowsLabels:\n", locName);
        return false;
    }
    r_msg2(cfg, "setShowsLabels:", shows ? 1 : 0, 0, 0, 0);
    printf("[SBC] labels: showsLabels=%s for %s\n", shows ? "YES" : "NO", locName);
    return true;
}

// Dock labels. Stock iOS draws the dock without app names; the same two levers
// Hide Labels uses can put them back, pointed the other way.
//
//  * iOS 18: the dock is its own icon location with its own layout
//    configuration, so setShowsLabels: on it survives relayouts. This is also
//    why Dock Labels and Hide Labels do not fight on 18 -- Hide Labels only
//    touches SBIconLocationRoot and SBIconLocationFolder.
//  * iOS 17: setShowsLabels: is a no-op there (issue #7), so clear
//    setLabelHidden: on each of the dock's own SBIconViews instead. The walk
//    runs on the main thread; a worker-thread view walk PAC-crashes
//    SpringBoard, same as the home-screen one above.
//
// The per-view pass runs on both versions: on 18 it makes the change visible
// immediately instead of waiting for the next relayout.
//
// Caveat on iOS 17: Hide Labels installs a process-wide _shouldShowLabel hook
// that answers NO for every SBIconView, the dock included. While that hook is
// up a rebuilt dock icon comes back unlabelled no matter what is set here.
static int set_dock_icon_labels(uint64_t iconCtrl, bool show, bool mayForceShowLabels)
{
    uint64_t mgr = try_msg0(iconCtrl, "iconManager");
    if (!mgr) { printf("[SBC] dock labels: nil iconManager\n"); return 0; }

    // Durable lever first, so a later relayout keeps the setting.
    uint64_t provider = try_msg0(mgr, "listLayoutProvider");
    if (provider) {
        set_shows_labels_for_location(provider, "SBIconLocationDock", show);
    }

    uint64_t dock = try_msg0(mgr, "dockListView");
    if (!dock) dock = try_msg0(iconCtrl, "dockListView");
    if (!r_is_objc_ptr(dock)) { printf("[SBC] dock labels: nil dockListView\n"); return 0; }

    uint64_t clsIconView = r_class("SBIconView");
    uint64_t selIsHidden = r_sel("isLabelHidden");
    if (!clsIconView || !r_sel("setLabelHidden:")) {
        printf("[SBC] dock labels: SBIconView/setLabelHidden: missing\n");
        return 0;
    }

    // Report what the first dock icon actually exposes. Clearing labelHidden
    // on four real icon views changed nothing on iOS 17 (chain log
    // 20261004-113402), and the guess that fits both that and Hide Labels
    // working is that _updateLabel computes "_shouldShowLabel && !labelHidden"
    // -- NO for a dock icon either way. Print the pieces rather than keep
    // inferring them. Runs before the relabel pass below, so a forced YES
    // gives that pass something to build.
    uint64_t subs = r_msg2_main_retained(dock, "subviews");
    uint64_t first = 0;
    if (subs) r_array_items_of_class(subs, clsIconView, &first, 1);
    r_release(subs);
    if (first) {
        uint64_t v = first;
        uint64_t selShouldShow = r_sel("_shouldShowLabel");
        int responds = selShouldShow ? r_responds(v, "_shouldShowLabel") : 0;
        uint64_t shouldShow = responds ? r_msg_main(v, selShouldShow, 0, 0, 0, 0) : 2;
        printf("[SBC] dock labels: probe labelHidden=%llu _shouldShowLabel=%s"
               " labelView=%d _labelView=%d iconLabelView=%d alpha=%d\n",
               (unsigned long long)r_msg_main(v, selIsHidden, 0, 0, 0, 0),
               responds ? (shouldShow ? "YES" : "NO") : "absent",
               r_responds(v, "labelView"),
               r_responds(v, "_labelView"),
               r_responds(v, "iconLabelView"),
               r_responds(v, "setIconLabelAlpha:"));

        // Clearing labelHidden is not enough when the icon itself answers
        // "no label here": _updateLabel takes both into account. Force the
        // answer to YES, but only on the evidence of this probe -- never
        // speculatively, because this rewrites a method table inside a live
        // SpringBoard.
        if (show && responds && !shouldShow) {
            if (!mayForceShowLabels) {
                // Caller withheld permission (Hide icon labels holds this same
                // method). Today the caller also passes show=false in that case,
                // so this is belt and braces rather than a path you should see.
                printf("[SBC] dock labels: _shouldShowLabel=NO and forcing not allowed; "
                       "dock follows the home screen\n");
            } else if (sbcustomizer_swizzle_labels_shown()) {
                printf("[SBC] dock labels: forced _shouldShowLabel=YES for this session\n");
            }
        }
    }

    int changed = 0;
    uint64_t invHidden = 0;
    set_icon_views_label_hidden(dock, show ? 0 : 1, &invHidden, &changed);
    r_release(invHidden);

    printf("[SBC] dock labels: %s on %d icon view(s)\n", show ? "shown" : "hidden", changed);
    return changed;
}

// Public entry point. Called as a late home-screen step, after the dock has been
// resized and any auto-dock move has run, so every icon view that will exist is
// there to be relabelled. Session must be open.
int sbcustomizer_set_dock_labels_in_session(bool show, bool mayForceShowLabels)
{
    uint64_t cls = r_class("SBIconController");
    uint64_t iconCtrl = cls ? r_msg2(cls, "sharedInstance", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(iconCtrl)) { printf("[SBC] dock labels: no SBIconController\n"); return 0; }
    return set_dock_icon_labels(iconCtrl, show, mayForceShowLabels);
}

// True when at least one lever took the grid: the layout configuration
// (call completed) or at least one page model (read back).
static bool patch_homescreen_grid(uint64_t iconCtrl, int cols, int rows, bool hideLabels)
{
    bool providerOK = false;
    uint64_t mgr = try_msg0(iconCtrl, "iconManager");
    if (!mgr) { printf("[SBC] hs: nil iconManager\n"); return false; }

    uint64_t provider = try_msg0(mgr, "listLayoutProvider");
    if (provider) {

        uint64_t loc = r_cfstr("SBIconLocationRoot");
        if (!loc) {
            printf("[SBC] hs: cfstr failed\n");
        } else if (!r_responds(provider, "layoutForIconLocation:")) {
            printf("[SBC] hs: provider lacks layoutForIconLocation:\n");
        } else {
            uint64_t layout = r_msg2(provider, "layoutForIconLocation:", loc, 0, 0, 0);
            if (!layout) {
                printf("[SBC] hs: nil layout for root\n");
            } else {
                uint64_t cfg = try_msg0(layout, "layoutConfiguration");
                if (!cfg) {
                    printf("[SBC] hs: nil layoutConfiguration\n");
                } else if (!r_responds(cfg, "setNumberOfPortraitColumns:")) {
                    printf("[SBC] hs: cfg lacks setNumberOfPortraitColumns:\n");
                } else {
                    r_msg2(cfg, "setNumberOfPortraitColumns:", (uint64_t)cols, 0, 0, 0);
                    providerOK = r_last_call_ok();
                    if (r_responds(cfg, "setNumberOfPortraitRows:"))
                        r_msg2(cfg, "setNumberOfPortraitRows:", (uint64_t)rows, 0, 0, 0);
                    if (r_responds(cfg, "setNumberOfLandscapeColumns:"))
                        r_msg2(cfg, "setNumberOfLandscapeColumns:", (uint64_t)rows, 0, 0, 0);
                    if (r_responds(cfg, "setNumberOfLandscapeRows:"))
                        r_msg2(cfg, "setNumberOfLandscapeRows:", (uint64_t)cols, 0, 0, 0);
                    printf("[SBC] hs: provider cols=%d rows=%d\n", cols, rows);

                    if (hideLabels && r_responds(cfg, "setShowsLabels:")) {
                        r_msg2(cfg, "setShowsLabels:", 0, 0, 0, 0);
                        printf("[SBC] hs: showsLabels=NO\n");
                    }
                }
            }
        }

        // Root (home screen) is done above. Folders have their own layout
        // configuration, so extend the label switch to the folder location too.
        if (hideLabels) {
            set_shows_labels_for_location(provider, "SBIconLocationFolder", false);
        }
    } else {
        printf("[SBC] hs: nil listLayoutProvider\n");
    }

    int pages = patch_homescreen_list_models_v3(mgr, cols, rows);
    if (!providerOK && pages == 0) printf("[SBC] hs: no lever took the new grid\n");
    return providerOK || pages > 0;
}

// 1 = capacity confirmed; 0 = this page can't take it (no model, or the
// count isn't expressible as a supported grid) -- skipped, as before;
// -1 = outcome unknown (a lost reply or a read-back mismatch): the caller
// must not rebalance on top of a state it can't see.
typedef enum { SBCCapacityUnknown = -1, SBCCapacityUnsupported = 0, SBCCapacityConfirmed = 1 } SBCCapacityResult;

static SBCCapacityResult set_page_icon_capacity(uint64_t listView, int desired, int preferredCols,
                                                const char *tag)
{
    uint64_t model = list_view_model(listView);
    if (!r_is_objc_ptr(model)) return SBCCapacityUnsupported;

    const char *capacitySetters[] = {
        "setMaximumIconCount:",
        "setMaxIconCount:",
        "setMaximumNumberOfIcons:",
        NULL,
    };
    for (int i = 0; capacitySetters[i]; i++) {
        if (!r_responds(model, capacitySetters[i])) continue;
        r_msg2(model, capacitySetters[i], (uint64_t)desired, 0, 0, 0);
        if (!r_last_call_ok()) {
            printf("[SBC:ARRANGE] %s %s -> %d (reply unknown)\n",
                   tag, capacitySetters[i], desired);
            return SBCCapacityUnknown;
        }
        const char *capacityGetters[] = {
            "maximumIconCount",
            "maxIconCount",
            "maximumNumberOfIcons",
            NULL,
        };
        for (int g = 0; capacityGetters[g]; g++) {
            if (!r_responds(model, capacityGetters[g])) continue;
            uint64_t readback = r_msg2(model, capacityGetters[g], 0, 0, 0, 0);
            if (!r_last_call_ok() || readback != (uint64_t)desired) {
                printf("[SBC:ARRANGE] %s %s readback unknown/mismatch got=%llu expected=%d\n",
                       tag, capacityGetters[g], (unsigned long long)readback, desired);
                return SBCCapacityUnknown;
            }
            break;
        }
        printf("[SBC:ARRANGE] %s %s -> %d confirmed\n", tag, capacitySetters[i], desired);
        return SBCCapacityConfirmed;
    }

    int bestCols = 0;
    int bestRows = 0;
    int bestDistance = 999;
    for (int cols = 3; cols <= 7; cols++) {
        if (desired % cols != 0) continue;
        int rows = desired / cols;
        if (rows < 4 || rows > 8) continue;
        int distance = cols > preferredCols ? cols - preferredCols : preferredCols - cols;
        if (distance < bestDistance) {
            bestCols = cols;
            bestRows = rows;
            bestDistance = distance;
        }
    }
    if (!bestCols) {
        printf("[SBC:ARRANGE] %s cannot express exact capacity=%d as supported grid\n",
               tag, desired);
        return SBCCapacityUnsupported;
    }
    return patch_list_model_grid(listView, tag, bestCols, bestRows)
        ? SBCCapacityConfirmed : SBCCapacityUnsupported;
}

static uint64_t icon_array_count(uint64_t model)
{
    uint64_t icons = model_icons_retained(model);
    if (!r_is_objc_ptr(icons)) return UINT64_MAX;
    uint64_t count = r_msg2_main(icons, "count", 0, 0, 0, 0);
    bool countOK = r_last_main_ok();
    release_remote_object(icons);
    return countOK ? count : UINT64_MAX;
}

// Do not use CFRetain while redistributing pages. SBIconListModel and its
// icons array can be replaced as a consequence of the preceding grid change.
// Retaining a pointer returned by an earlier RemoteCall is therefore itself
// unsafe: on arm64e CFRetain PAC-crashes when that transient pointer has gone
// stale. Each accessor below is instead completed synchronously on the main
// thread and the result is consumed immediately.
static uint64_t icon_array_count_transient(uint64_t model)
{
    if (!r_is_objc_ptr(model)) return UINT64_MAX;
    uint64_t icons = r_msg2_main(model, "icons", 0, 0, 0, 0);
    if (!r_last_main_ok() || !r_is_objc_ptr(icons)) return UINT64_MAX;
    uint64_t count = r_msg2_main(icons, "count", 0, 0, 0, 0);
    return r_last_main_ok() ? count : UINT64_MAX;
}

// Per-arrange cache of page list views. iconListViewAtIndex: returns the SAME
// list view across icon mutations -- only listView.model is rebuilt -- so once
// we know the view for a page we can skip re-resolving it and re-fetch only the
// model. page_model_at is called ~5x per icon move and dominated the arrange
// cost (~35-40%). Keyed on rootFolder so a different controller can't reuse a
// stale entry; a nil model triggers a one-shot re-resolve in case a view really
// did get torn down. reset_page_view_cache() clears it at each arrange entry.
#define SBC_PAGE_VIEW_CACHE_MAX 64
static uint64_t gPageViewCache[SBC_PAGE_VIEW_CACHE_MAX];
static uint64_t gPageViewCacheRoot;

static void reset_page_view_cache(uint64_t rootFolder)
{
    memset(gPageViewCache, 0, sizeof(gPageViewCache));
    gPageViewCacheRoot = rootFolder;
}

static uint64_t page_model_at(uint64_t rootFolder, uint64_t page)
{
    bool cacheable = (rootFolder == gPageViewCacheRoot &&
                      page < SBC_PAGE_VIEW_CACHE_MAX);
    uint64_t listView = cacheable ? gPageViewCache[page] : 0;
    if (!r_is_objc_ptr(listView)) {
        listView = r_msg2_main(rootFolder, "iconListViewAtIndex:", page, 0, 0, 0);
        if (!r_last_main_ok()) return 0;
        if (cacheable) gPageViewCache[page] = listView;
    }
    if (!r_is_objc_ptr(listView)) return 0;
    uint64_t model = r_msg2_main(listView, "model", 0, 0, 0, 0);
    if (!r_last_main_ok()) return 0;
    if (!r_is_objc_ptr(model) && cacheable) {
        // Cached view no longer yields a model -- re-resolve once and retry.
        gPageViewCache[page] = 0;
        listView = r_msg2_main(rootFolder, "iconListViewAtIndex:", page, 0, 0, 0);
        if (!r_last_main_ok()) return 0;
        if (!r_is_objc_ptr(listView)) return 0;
        gPageViewCache[page] = listView;
        model = r_msg2_main(listView, "model", 0, 0, 0, 0);
        if (!r_last_main_ok()) return 0;
    }
    return model;
}

static uint64_t icon_at_index_transient(uint64_t model, uint64_t index)
{
    if (!r_is_objc_ptr(model)) return 0;
    uint64_t icons = r_msg2_main(model, "icons", 0, 0, 0, 0);
    if (!r_is_objc_ptr(icons)) return 0;
    uint64_t count = r_msg2_main(icons, "count", 0, 0, 0, 0);
    if (!r_last_main_ok() || index >= count) return 0;
    return r_msg2_main(icons, "objectAtIndex:", index, 0, 0, 0);
}

// 1 = this page model holds the icon, 0 = it doesn't, -1 = unreadable.
static int model_contains_icon(uint64_t model, uint64_t icon)
{
    if (!r_is_objc_ptr(model) || !r_is_objc_ptr(icon)) return -1;
    uint64_t icons = r_msg2_main(model, "icons", 0, 0, 0, 0);
    if (!r_last_main_ok() || !r_is_objc_ptr(icons)) return -1;
    uint64_t index = r_msg2_main(icons, "indexOfObjectIdenticalTo:", icon, 0, 0, 0);
    if (!r_last_main_ok()) return -1;
    return index == (uint64_t)NSNotFound ? 0 : 1;
}

// Grid cells of a page model (columns x rows); UINT64_MAX when unreadable.
static uint64_t model_grid_cells(uint64_t model, uint64_t *colsOut)
{
    if (!r_is_objc_ptr(model) || !r_responds(model, "gridSize")) return UINT64_MAX;
    uint64_t grid = r_msg2(model, "gridSize", 0, 0, 0, 0);
    if (!r_last_call_ok()) return UINT64_MAX;
    uint64_t cols = grid & 0xffffULL;
    uint64_t rows = (grid >> 16) & 0xffffULL;
    if (!cols || !rows) return UINT64_MAX;
    if (colsOut) *colsOut = cols;
    return cols * rows;
}

// Adds rows to a page's grid until it has `needed` cells. Must run BEFORE the
// icon that needs the cell is inserted: a page drops what doesn't fit at the
// moment of the insert (see arrange_make_room), growing afterwards is too late.
static bool grow_model_grid_to_fit(uint64_t model, uint64_t needed, uint64_t page)
{
    uint64_t cols = 0;
    uint64_t cells = model_grid_cells(model, &cols);
    if (cells == UINT64_MAX) return false;
    if (cells >= needed) return true;
    if (!r_responds(model, "setGridSize:")) return false;
    uint64_t rows = (needed + cols - 1) / cols;
    uint64_t newGrid = ((rows & 0xffffULL) << 16) | (cols & 0xffffULL);
    r_msg2(model, "setGridSize:", newGrid, 0, 0, 0);
    if (!r_last_call_ok()) return false;
    printf("[SBC:ARRANGE] page[%llu] grid grown to %llux%llu so %llu icon(s) fit\n",
           page, cols, rows, needed);
    return true;
}

static uint64_t wait_for_page_count(uint64_t rootFolder, uint64_t page,
                                    uint64_t expected)
{
    uint64_t count = UINT64_MAX;
    for (int attempt = 0; attempt < 5; attempt++) {
        count = icon_array_count_transient(page_model_at(rootFolder, page));
        if (count == expected) break;
        usleep(5000);
    }
    return count;
}

// After a mutation whose reply was lost, the page count is the only
// authority: the mutation either ran or it didn't, so wait for the count to
// settle at either candidate. Returns the last count read (UINT64_MAX if the
// count itself is unreadable).
static uint64_t settle_count_either(uint64_t rootFolder, uint64_t page,
                                    uint64_t valueIfRan, uint64_t valueIfNot)
{
    uint64_t count = UINT64_MAX;
    for (int attempt = 0; attempt < 5; attempt++) {
        count = icon_array_count_transient(page_model_at(rootFolder, page));
        if (count == valueIfRan || count == valueIfNot) break;
        usleep(5000);
    }
    return count;
}

// Re-insert an icon that was verifiably removed from this page. An insert's
// own reply proves nothing (a lost reply can mean it ran), so the count is
// authoritative: retry only while the icon is verifiably absent, stop once it
// is back — never a blind re-insert that could duplicate it. Without the
// verification, one lost reply here strands the icon outside every model
// until the next respring.
static bool restore_icon_to_page(uint64_t rootFolder, uint64_t page,
                                 uint64_t index, uint64_t icon,
                                 uint64_t expectedCount, const char *tag)
{
    for (int attempt = 0; attempt < 3; attempt++) {
        uint64_t model = page_model_at(rootFolder, page);
        if (!r_is_objc_ptr(model)) break;
        insert_icon_into_model(model, index, icon);
        uint64_t count = wait_for_page_count(rootFolder, page, expectedCount);
        if (count == expectedCount) return true;
        if (count == UINT64_MAX) break;   // can't verify: a blind retry could duplicate
        printf("[SBC:MOVE] %s restore attempt %d unconfirmed (count %llu != %llu); retrying\n",
               tag, attempt + 1, count, expectedCount);
    }
    printf("[SBC:MOVE] %s RESTORE FAILED — the icon may be missing until the next respring\n", tag);
    return false;
}

static bool move_icon_between_pages(uint64_t rootFolder,
                                    uint64_t sourcePage, uint64_t sourceIndex,
                                    uint64_t destinationPage, uint64_t destinationIndex,
                                    uint64_t sourceCountBefore,
                                    uint64_t destinationCountBefore,
                                    uint64_t icon, const char *tag)
{
    uint64_t sourceModel = page_model_at(rootFolder, sourcePage);
    uint64_t destinationModel = page_model_at(rootFolder, destinationPage);
    if (!r_is_objc_ptr(sourceModel) || !r_is_objc_ptr(destinationModel) ||
        !r_is_objc_ptr(icon)) {
        printf("[SBC:MOVE] %s unsupported page mutation\n", tag);
        return false;
    }
    if (sourceCountBefore == UINT64_MAX || destinationCountBefore == UINT64_MAX ||
        sourceIndex >= sourceCountBefore || destinationIndex > destinationCountBefore) {
        printf("[SBC:MOVE] %s invalid counts source=%llu index=%llu destination=%llu index=%llu\n",
               tag, sourceCountBefore, sourceIndex,
               destinationCountBefore, destinationIndex);
        return false;
    }
    if (!remove_icon_from_model(sourceModel, sourceIndex, icon)) {
        // The reply was lost: the removal may still have run. Bailing blind
        // here would leave a removed icon detached from every page until the
        // next respring — the count is authoritative.
        uint64_t settled = settle_count_either(rootFolder, sourcePage,
                                               sourceCountBefore - 1, sourceCountBefore);
        if (settled == sourceCountBefore) {
            printf("[SBC:MOVE] %s removal reply lost; the removal did not run\n", tag);
            return false;
        }
        if (settled != sourceCountBefore - 1) {
            printf("[SBC:MOVE] %s removal outcome unreadable %llu -> %llu\n",
                   tag, sourceCountBefore, settled);
            return false;
        }
        printf("[SBC:MOVE] %s removal reply lost but the removal ran; continuing\n", tag);
    }
    uint64_t sourceCountAfter = wait_for_page_count(
        rootFolder, sourcePage, sourceCountBefore - 1);
    if (sourceCountAfter != sourceCountBefore - 1) {
        printf("[SBC:MOVE] %s source count mismatch %llu -> %llu\n",
               tag, sourceCountBefore, sourceCountAfter);
        return false;
    }

    // Removal can rebuild the destination page model as well.
    destinationModel = page_model_at(rootFolder, destinationPage);
    // The count check is authoritative: a failed insert status doesn't mean it
    // didn't run, and restoring an icon that did land would duplicate it.
    insert_icon_into_model(destinationModel, destinationIndex, icon);
    {
        uint64_t destinationCountAfter = wait_for_page_count(
            rootFolder, destinationPage, destinationCountBefore + 1);
        if (destinationCountAfter == destinationCountBefore + 1) return true;
        printf("[SBC:MOVE] %s destination count mismatch %llu -> %llu\n",
               tag, destinationCountBefore, destinationCountAfter);
    }

    // A full page keeps its count by dropping its own last icon when one is
    // inserted, so an unchanged count does not prove the insert didn't run.
    // Restoring an icon that did land would put it on two pages.
    if (model_contains_icon(page_model_at(rootFolder, destinationPage), icon) == 1) {
        printf("[SBC:MOVE] %s landed, but page[%llu] was full and dropped an icon for it\n",
               tag, destinationPage);
        return false;
    }

    printf("[SBC:MOVE] %s insertion failed; restoring source page\n", tag);
    restore_icon_to_page(rootFolder, sourcePage, sourceIndex, icon,
                         sourceCountBefore, tag);
    return false;
}

// Fast move: remove + re-resolve destination + insert, WITHOUT the two
// wait_for_page_count settles move_icon_between_pages does per move. Those
// settles are ~6 remote round trips each move, re-reading a count the caller
// already tracks; the arrange verifies each page's final count once instead (see
// rebalance_impl) and falls back to the settling path if that check ever fails.
// The destination re-resolve is kept -- removal can rebuild the destination page
// model. A mutation whose reply is lost is settled by count on the spot: a
// blind bail would leave a removed-but-not-reinserted icon detached from every
// page until the next respring, and a blind re-insert could duplicate one that
// did land. Only an unreadable count defers (*needsVerify) to the slow,
// count-verified re-run. sourceModel is the model the caller just read `icon`
// from: nothing mutates between that read and the removal, so re-resolving it
// would only repeat a ~6 round-trip main-thread lookup per move.
// sourceCountBefore/destinationCountBefore are the caller-tracked page counts.
static bool move_icon_fast(uint64_t rootFolder, uint64_t sourceModel,
                           uint64_t sourcePage, uint64_t sourceIndex,
                           uint64_t destinationPage, uint64_t destinationIndex,
                           uint64_t sourceCountBefore, uint64_t destinationCountBefore,
                           uint64_t icon, const char *tag, bool *needsVerify)
{
    *needsVerify = false;
    if (!r_is_objc_ptr(sourceModel) || !r_is_objc_ptr(icon) ||
        sourceCountBefore == UINT64_MAX || destinationCountBefore == UINT64_MAX) {
        printf("[SBC:MOVE] %s unsupported page mutation\n", tag);
        return false;
    }
    if (!remove_icon_from_model(sourceModel, sourceIndex, icon)) {
        // The reply was lost: the removal may still have run.
        uint64_t settled = settle_count_either(rootFolder, sourcePage,
                                               sourceCountBefore - 1, sourceCountBefore);
        if (settled == sourceCountBefore) {
            printf("[SBC:MOVE] %s removal reply lost; the removal did not run\n", tag);
            return false;
        }
        if (settled != sourceCountBefore - 1) {
            printf("[SBC:MOVE] %s removal outcome unreadable %llu -> %llu\n",
                   tag, sourceCountBefore, settled);
            *needsVerify = true;   // re-read live counts before moving anything else
            return false;
        }
        printf("[SBC:MOVE] %s removal reply lost but the removal ran; continuing\n", tag);
    }
    uint64_t destinationModel = page_model_at(rootFolder, destinationPage);
    if (!r_is_objc_ptr(destinationModel)) {
        // Nothing was sent to the destination: the icon is certainly detached,
        // so putting it back can't duplicate it — but the restore itself is
        // verified, because its own reply can be lost too.
        printf("[SBC:MOVE] %s destination unavailable; restoring source page\n", tag);
        restore_icon_to_page(rootFolder, sourcePage, sourceIndex, icon,
                             sourceCountBefore, tag);
        return false;
    }
    if (!insert_icon_into_model(destinationModel, destinationIndex, icon)) {
        // The reply was lost: the insert may still have run. If it verifiably
        // did not, the icon is detached NOW — put it back before it is lost
        // until the next respring.
        uint64_t settled = settle_count_either(rootFolder, destinationPage,
                                               destinationCountBefore + 1, destinationCountBefore);
        if (settled == destinationCountBefore + 1) {
            printf("[SBC:MOVE] %s insertion reply lost but the insert ran\n", tag);
            return true;
        }
        if (settled == destinationCountBefore &&
            model_contains_icon(page_model_at(rootFolder, destinationPage), icon) == 1) {
            // Same count, but the icon is there: the page was full and
            // dropped one of its own. Not a case for a restore.
            printf("[SBC:MOVE] %s landed, but page[%llu] was full and dropped an icon for it\n",
                   tag, destinationPage);
            *needsVerify = true;
            return false;
        }
        if (settled == destinationCountBefore) {
            printf("[SBC:MOVE] %s insertion reply lost and the insert did not run; restoring source page\n", tag);
            restore_icon_to_page(rootFolder, sourcePage, sourceIndex, icon,
                                 sourceCountBefore, tag);
            return false;
        }
        printf("[SBC:MOVE] %s insertion outcome unreadable; deferring to verified path\n", tag);
        *needsVerify = true;
        return false;
    }
    return true;
}

// ---- Rebalance -------------------------------------------------------------
//
// A page list never holds more than its grid for long: when an icon is
// inserted into a page that is already full, SpringBoard drops ("bounces")
// that page's trailing icons to make the count fit again. Its own folder code
// catches what is bounced and puts it on the next page; a direct
// insertIcon:atIndex: on the list model -- which is what the arrange does --
// gets it handed back as a return value nobody can use, so the icon ends up
// on no page until the next respring.
//
// That was the "missing icon after a run" bug (Dec 2026 log: page[1] 28 icons,
// page[2] full at 25, moved=3, no failed move -- and three apps gone; the
// same signature on Nov 20 and Nov 22, where the page after the overflowing
// one always read exactly 25 and nothing ever cascaded further). The count
// never showed it: the fast path assumed the next page grew by one per insert
// and never re-read it.
//
// So an insert must never hit a full page. arrange_make_room passes a full
// page's own last icon on first (recursively, growing the last page's grid
// when there is no next page), and every page's live count is compared with
// the tracked one when the loop reaches it.
typedef struct {
    uint64_t rootFolder;
    uint64_t pages;
    int firstPageIcons;
    int otherPageIcons;
    bool fast;
    bool needsVerify;                          // re-run with per-move verification
    int moved;
    uint64_t counts[SBC_PAGE_VIEW_CACHE_MAX];  // tracked icon count per page
    uint64_t cells[SBC_PAGE_VIEW_CACHE_MAX];   // grid cells per page, read on demand
} SBCArrange;

static uint64_t arrange_target(const SBCArrange *a, uint64_t page)
{
    return (uint64_t)(page == 0 ? a->firstPageIcons : a->otherPageIcons);
}

static bool arrange_read_count(SBCArrange *a, uint64_t page)
{
    if (a->counts[page] == UINT64_MAX) {
        a->counts[page] = icon_array_count_transient(page_model_at(a->rootFolder, page));
    }
    return a->counts[page] != UINT64_MAX;
}

static bool arrange_push_last_forward(SBCArrange *a, uint64_t page);

// Leaves room for one more icon on `page`. False when that can't be
// guaranteed; nothing may be inserted into the page then.
static bool arrange_make_room(SBCArrange *a, uint64_t page)
{
    if (page >= a->pages) return false;
    if (!arrange_read_count(a, page)) {
        a->needsVerify = a->fast;   // the per-move path re-reads live counts
        return false;
    }
    uint64_t model = page_model_at(a->rootFolder, page);
    if (page + 1 >= a->pages) {
        // No page to pass icons on to: grow the grid instead, before the
        // insert. Unreadable grid: nothing to compare with, as before.
        uint64_t cells = model_grid_cells(model, NULL);
        if (cells == UINT64_MAX || a->counts[page] < cells) return true;
        bool grown = grow_model_grid_to_fit(model, a->counts[page] + 1, page);
        // A grid change can rebuild the list view and its model.
        reset_page_view_cache(a->rootFolder);
        return grown;
    }
    if (a->cells[page] == UINT64_MAX) a->cells[page] = model_grid_cells(model, NULL);
    uint64_t limit = arrange_target(a, page);
    // A page whose grid couldn't be set to the target count keeps a smaller one.
    if (a->cells[page] != UINT64_MAX && a->cells[page] < limit) limit = a->cells[page];
    while (a->counts[page] >= limit) {
        if (!arrange_push_last_forward(a, page)) return false;
    }
    return true;
}

// Moves the last icon of `page` to the front of the next page, which keeps
// the order of an overflow block. Room is made on the next page first.
static bool arrange_push_last_forward(SBCArrange *a, uint64_t page)
{
    uint64_t next = page + 1;
    if (next >= a->pages || !arrange_read_count(a, page) || a->counts[page] == 0) return false;
    if (!arrange_make_room(a, next)) return false;
    // Making room can have changed a grid; read the model after it.
    uint64_t model = page_model_at(a->rootFolder, page);
    uint64_t index = a->counts[page] - 1;
    uint64_t icon = icon_at_index_transient(model, index);
    if (!r_is_objc_ptr(icon)) return false;
    bool didMove;
    if (a->fast) {
        bool needsVerify = false;
        didMove = move_icon_fast(a->rootFolder, model, page, index, next, 0,
                                 a->counts[page], a->counts[next],
                                 icon, "page overflow", &needsVerify);
        if (needsVerify) a->needsVerify = true;
    } else {
        didMove = move_icon_between_pages(a->rootFolder, page, index, next, 0,
                                          a->counts[page], a->counts[next],
                                          icon, "page overflow");
    }
    if (!didMove) return false;
    a->counts[page]--;
    a->counts[next]++;
    a->moved++;
    return true;
}

// fast=true drops the per-move settles and verifies each page's final count once.
// If that single check ever disagrees with the tracked count, the whole arrange
// is re-run with fast=false -- move_icon_between_pages settling every move --
// which re-reads live counts and self-corrects. So a surprise costs a slow
// re-run, never a wrong arrangement.
static int rebalance_impl(uint64_t rootFolder, uint64_t count,
                          int firstPageIcons, int otherPageIcons, bool fast)
{
    if (count > SBC_PAGE_VIEW_CACHE_MAX) count = SBC_PAGE_VIEW_CACHE_MAX;
    // Static: the struct is ~1 KB and the slow re-run recurses once.
    static SBCArrange arrange;
    SBCArrange *a = &arrange;
    memset(a, 0, sizeof(*a));
    a->rootFolder = rootFolder;
    a->pages = count;
    a->firstPageIcons = firstPageIcons;
    a->otherPageIcons = otherPageIcons;
    a->fast = fast;
    for (uint64_t i = 0; i < SBC_PAGE_VIEW_CACHE_MAX; i++) {
        a->counts[i] = UINT64_MAX;
        a->cells[i] = UINT64_MAX;
    }

    bool failed = false;
    reset_page_view_cache(rootFolder);
    // Donor cursor, carried across pages -- see the fill loop below.
    uint64_t donorPage = 0;
    for (uint64_t page = 0; page + 1 < count; page++) {
        uint64_t model = page_model_at(rootFolder, page);
        if (!r_is_objc_ptr(model)) {
            failed = true;
            continue;
        }
        uint64_t desired = arrange_target(a, page);
        uint64_t current = icon_array_count_transient(model);
        if (current == UINT64_MAX) {
            printf("[SBC:ARRANGE] page[%llu] icon array unavailable\n", page);
            failed = true;
            continue;
        }
        // Icons were pushed into this page from the one before it: the live
        // count must be the tracked one. A lower count means the page dropped
        // icons instead of taking them.
        if (a->counts[page] != UINT64_MAX && a->counts[page] != current) {
            printf("[SBC:ARRANGE] page[%llu] holds %llu icon(s), %llu expected after the moves into it\n",
                   page, current, a->counts[page]);
            if (fast) {
                return rebalance_impl(rootFolder, count, firstPageIcons,
                                      otherPageIcons, false);
            }
            failed = true;
        }
        a->counts[page] = current;
        uint64_t before = current;

        // Push overflow forward. Taking the last icon and inserting it at
        // index zero preserves the original order of the overflow block.
        while (a->counts[page] > desired) {
            if (!arrange_push_last_forward(a, page)) {
                // Outcome unknown: re-run with per-move verification, which
                // re-reads live counts instead of trusting ours.
                if (fast && a->needsVerify) {
                    return rebalance_impl(rootFolder, count, firstPageIcons,
                                          otherPageIcons, false);
                }
                return -1;
            }
        }

        // Fill a short page from the first non-empty later page. This also
        // closes gaps when SpringBoard has left an empty intermediate page.
        //
        // donorPage persists across both this loop and the outer page loop.
        // The scan used to restart at page+1 for every single icon, so filling
        // a 25-icon page whose donor sat four pages away re-walked those four
        // pages 25 times over -- and each step of that walk is four remote
        // round trips. A page the scan has passed was empty, and an empty page
        // has nothing to push forward, so nothing puts icons back between
        // `page` and `donorPage`. Counts come from the tracked array, which
        // every move keeps current.
        while (a->counts[page] < desired) {
            if (donorPage <= page) donorPage = page + 1;
            while (donorPage < count) {
                if (!arrange_read_count(a, donorPage)) {
                    failed = true;
                    break;
                }
                if (a->counts[donorPage] > 0) break;
                donorPage++;
            }
            if (failed) break;
            if (donorPage >= count) break;
            uint64_t donorModel = page_model_at(rootFolder, donorPage);
            uint64_t icon = icon_at_index_transient(donorModel, 0);
            bool didMove;
            bool needsVerify = false;
            if (fast) {
                didMove = r_is_objc_ptr(icon) &&
                    move_icon_fast(rootFolder, donorModel, donorPage, 0, page, a->counts[page],
                                   a->counts[donorPage], a->counts[page],
                                   icon, "page fill", &needsVerify);
            } else {
                didMove = r_is_objc_ptr(icon) &&
                    move_icon_between_pages(rootFolder, donorPage, 0,
                                            page, a->counts[page],
                                            a->counts[donorPage], a->counts[page],
                                            icon, "page fill");
            }
            if (!didMove) {
                // Insert status unknown: re-run with per-move verification,
                // which re-reads live counts instead of trusting ours.
                if (needsVerify) {
                    return rebalance_impl(rootFolder, count, firstPageIcons,
                                          otherPageIcons, false);
                }
                return -1;
            }
            a->moved++;
            a->counts[page]++;
            a->counts[donorPage]--;
        }

        // Batch verify: one settle per page replaces the two-per-move settles.
        // On this path counts update synchronously, so a mismatch means a
        // mutation silently missed -- re-run the whole arrange with per-move
        // verification, which re-reads live counts and self-corrects.
        if (fast) {
            uint64_t verifyCount = wait_for_page_count(rootFolder, page, a->counts[page]);
            if (verifyCount != a->counts[page]) {
                printf("[SBC:ARRANGE] page[%llu] batch verify mismatch "
                       "(expected %llu got %llu); re-running with per-move "
                       "verification\n", page, a->counts[page], verifyCount);
                return rebalance_impl(rootFolder, count, firstPageIcons,
                                      otherPageIcons, false);
            }
        }

        printf("[SBC:ARRANGE] page[%llu] icons %llu -> %llu target=%llu\n",
               page, before, a->counts[page], desired);
    }

    // The loop above never processes the final page -- there is no page+1 to
    // receive its overflow, and no API here to append a home-screen page.
    // arrange_make_room grows its grid before an icon is pushed into it; this
    // covers a last page that already held more than its grid shows when the
    // arrange started (a grid shrink doesn't drop icons, only an insert does).
    if (!failed && count > 0) {
        uint64_t lastPage  = count - 1;
        uint64_t lastModel = page_model_at(rootFolder, lastPage);
        uint64_t lastCount = icon_array_count_transient(lastModel);
        uint64_t lastCap   = arrange_target(a, lastPage);
        if (!r_is_objc_ptr(lastModel) || lastCount == UINT64_MAX) {
            failed = true;
        } else {
            if (a->counts[lastPage] != UINT64_MAX && a->counts[lastPage] != lastCount) {
                printf("[SBC:ARRANGE] last page[%llu] holds %llu icon(s), %llu expected after the moves into it\n",
                       lastPage, lastCount, a->counts[lastPage]);
                if (fast) {
                    return rebalance_impl(rootFolder, count, firstPageIcons,
                                          otherPageIcons, false);
                }
                failed = true;
            }
            if (lastCount > lastCap) {
                uint64_t cells = model_grid_cells(lastModel, NULL);
                if (cells != UINT64_MAX && cells < lastCount) {
                    if (!grow_model_grid_to_fit(lastModel, lastCount, lastPage)) return -1;
                    reset_page_view_cache(rootFolder);
                    printf("[SBC:ARRANGE] last page[%llu] overflow %llu > cap %llu; grid grown "
                           "so no icon is left off-grid\n", lastPage, lastCount, lastCap);
                }
            }
        }
    }
    return failed ? -1 : a->moved;
}

// ---- Remembered pages ------------------------------------------------------
//
// Between runs SpringBoard is back on its own grid (one row more per page), so
// every arranged page has a free row. Whatever iOS places by itself (a
// reinstalled or restored app, one added back from the App Library) lands in
// the first free slot, and the next arrange used to push each page's LAST
// icons forward -- the newcomers -- to the front of the next page, which is
// rarely where they came from (Nov 2026 log: page[1] 28 icons, moved=3, and
// the user's page order changed; page[2] was read as 22 at the time but was
// full -- see "Rebalance"). So the arrange remembers which
// page every app ended on and sends icons in a page's free row (past its
// target count) back to their remembered page while that page is short.
// Icons inside the target count are never touched here, so an app the user
// dragged onto a page stays; anything not handled falls through to the usual
// push-forward / fill rebalance.
static NSString *const kSBCRememberedPagesKey = @"SBCArrangeRememberedPages";

// Bundle ID of an app icon, or nil (folders, widgets, web clips). Same
// SBApplication path as icon_matches_bundle; on the main thread because the
// arrange mutates these models there.
static NSString *icon_bundle_id(uint64_t icon)
{
    if (!r_is_objc_ptr(icon) || !r_responds(icon, "application")) return nil;
    uint64_t app = r_msg2_main(icon, "application", 0, 0, 0, 0);
    if (!r_last_main_ok() || !r_is_objc_ptr(app) || !r_responds(app, "bundleIdentifier")) return nil;
    uint64_t value = r_msg2_main(app, "bundleIdentifier", 0, 0, 0, 0);
    if (!r_last_main_ok() || !r_is_objc_ptr(value)) return nil;
    char actual[192] = {0};
    if (!r_read_nsstring(value, actual, sizeof(actual)) || !actual[0]) return nil;
    return [NSString stringWithUTF8String:actual];
}

static void remember_page_layout(uint64_t rootFolder, uint64_t count)
{
    NSMutableArray<NSArray<NSString *> *> *pages = [NSMutableArray array];
    NSUInteger apps = 0;
    for (uint64_t page = 0; page < count; page++) {
        uint64_t model = page_model_at(rootFolder, page);
        uint64_t n = icon_array_count_transient(model);
        if (n == UINT64_MAX) {
            printf("[SBC:ARRANGE] page[%llu] unreadable; page memory not updated\n", page);
            return;
        }
        NSMutableArray<NSString *> *ids = [NSMutableArray arrayWithCapacity:(NSUInteger)n];
        for (uint64_t i = 0; i < n; i++) {
            NSString *bundleID = icon_bundle_id(icon_at_index_transient(model, i));
            if (bundleID.length) apps++;
            [ids addObject:bundleID ?: @""];
        }
        [pages addObject:ids];
    }
    // Name the apps that came onto or left the Home Screen since the last
    // arrange (Nov 2026: 161 apps before a respring, 164 after, no failed
    // move logged -- the log couldn't say which).
    NSArray *previous = [NSUserDefaults.standardUserDefaults arrayForKey:kSBCRememberedPagesKey];
    if (previous.count) {
        NSMutableSet<NSString *> *before = [NSMutableSet set];
        for (id ids in previous) {
            if ([ids isKindOfClass:NSArray.class]) [before addObjectsFromArray:ids];
        }
        NSMutableSet<NSString *> *now = [NSMutableSet set];
        for (NSArray *ids in pages) [now addObjectsFromArray:ids];
        [before removeObject:@""];
        [now removeObject:@""];
        NSMutableSet<NSString *> *added = [now mutableCopy];
        [added minusSet:before];
        NSMutableSet<NSString *> *gone = [before mutableCopy];
        [gone minusSet:now];
        for (NSString *bundleID in added) {
            printf("[SBC:ARRANGE] on the Home Screen since the last arrange: %s\n", bundleID.UTF8String);
        }
        for (NSString *bundleID in gone) {
            printf("[SBC:ARRANGE] no longer on the Home Screen since the last arrange: %s\n", bundleID.UTF8String);
        }
    }
    [NSUserDefaults.standardUserDefaults setObject:pages forKey:kSBCRememberedPagesKey];
    printf("[SBC:ARRANGE] remembered %llu page(s), %lu app icon(s)\n",
           count, (unsigned long)apps);
}

// counts: the caller's fresh icon count per page (updated here as icons move).
static int return_overflow_to_remembered_pages(uint64_t rootFolder, uint64_t count,
                                               int firstPageIcons, int otherPageIcons,
                                               uint64_t *counts)
{
    NSArray *remembered = [NSUserDefaults.standardUserDefaults arrayForKey:kSBCRememberedPagesKey];
    if (remembered.count == 0 || count == 0 || count > SBC_PAGE_VIEW_CACHE_MAX) return 0;

    // bundle ID -> (page, index) where the last arrange left it.
    NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *where = [NSMutableDictionary dictionary];
    [remembered enumerateObjectsUsingBlock:^(id ids, NSUInteger page, BOOL *stop) {
        if (![ids isKindOfClass:NSArray.class]) return;
        [(NSArray *)ids enumerateObjectsUsingBlock:^(id bundleID, NSUInteger index, BOOL *stop2) {
            if ([bundleID isKindOfClass:NSString.class] && [bundleID length] && !where[bundleID]) {
                where[bundleID] = @[@(page), @(index)];
            }
        }];
    }];

    int moved = 0;
    for (uint64_t page = 0; page < count; page++) {
        uint64_t desired = (uint64_t)(page == 0 ? firstPageIcons : otherPageIcons);
        if (counts[page] <= desired) continue;
        // Only the free-row block (index >= desired), last first, so the
        // indices still to visit don't shift.
        for (uint64_t i = counts[page]; i > desired && counts[page] > desired; ) {
            i--;
            uint64_t icon = icon_at_index_transient(page_model_at(rootFolder, page), i);
            NSString *bundleID = icon_bundle_id(icon);
            NSArray<NSNumber *> *pos = bundleID.length ? where[bundleID] : nil;
            if (!pos) continue;
            uint64_t home = pos[0].unsignedLongLongValue;
            if (home == page || home >= count) continue;
            uint64_t homeDesired = (uint64_t)(home == 0 ? firstPageIcons : otherPageIcons);
            if (counts[home] >= homeDesired) continue;
            uint64_t index = pos[1].unsignedLongLongValue;
            if (index > counts[home]) index = counts[home];
            if (!move_icon_between_pages(rootFolder, page, i, home, index,
                                         counts[page], counts[home], icon, "remembered page")) {
                // Restored (or unknown): leave the rest to the verified rebalance.
                printf("[SBC:ARRANGE] returning %s failed; rebalancing instead\n",
                       bundleID.UTF8String);
                return moved;
            }
            printf("[SBC:ARRANGE] %s: page[%llu] free row -> back to page[%llu] index %llu\n",
                   bundleID.UTF8String, page, home, index);
            counts[page]--;
            counts[home]++;
            moved++;
        }
    }
    if (moved) printf("[SBC:ARRANGE] returned %d icon(s) to their remembered page\n", moved);
    return moved;
}

// ---- Dropped-icon check ----------------------------------------------------
//
// Safety net for the rebalance: no icon may be on a page before an arrange and
// on none after it. The page lists are read before the first move and again
// afterwards; an icon that fell out (see "Rebalance" above for the one known
// way) is named in the log and put back on a page with room. Without this it
// would stay invisible until the next respring.
#define SBC_SNAPSHOT_MAX_ICONS 2048
#define SBC_SNAPSHOT_PAGE_MAX  256

typedef struct {
    bool taken;
    uint64_t pages;
    // Immutable copies of each page's icon array, held until the check is
    // done: they keep an icon alive that no page list holds any more.
    uint64_t keepAlive[SBC_PAGE_VIEW_CACHE_MAX];
    uint32_t start[SBC_PAGE_VIEW_CACHE_MAX + 1];
    uint64_t icons[SBC_SNAPSHOT_MAX_ICONS];
} SBCIconSnapshot;
static SBCIconSnapshot gArrangeSnapshot;

// The icon objects on a page, read from an immutable copy of its icon array.
// -1 when the page can't be read completely. With keepAlive the copy is
// handed to the caller (r_release it), otherwise it is released here.
static int page_icon_pointers(uint64_t model, uint64_t *out, int cap, uint64_t *keepAlive)
{
    if (keepAlive) *keepAlive = 0;
    if (!r_is_objc_ptr(model) || cap <= 0) return -1;
    uint64_t icons = r_msg2_main(model, "icons", 0, 0, 0, 0);
    if (!r_last_main_ok() || !r_is_objc_ptr(icons)) return -1;
    uint64_t copy = r_msg2_main(icons, "copy", 0, 0, 0, 0);   // owned
    if (!r_last_main_ok() || !r_is_objc_ptr(copy)) return -1;
    int n = -1;
    uint64_t count = r_msg2_main(copy, "count", 0, 0, 0, 0);
    if (r_last_main_ok() && count <= (uint64_t)cap) {
        n = count ? r_array_items_of_class(copy, 0, out, cap) : 0;
        if (n < 0 || (uint64_t)n != count) n = -1;
    }
    if (n >= 0 && keepAlive) *keepAlive = copy;
    else r_release(copy);
    return n;
}

static void arrange_snapshot_release(void)
{
    SBCIconSnapshot *s = &gArrangeSnapshot;
    for (uint64_t page = 0; page < SBC_PAGE_VIEW_CACHE_MAX; page++) {
        if (s->keepAlive[page]) r_release(s->keepAlive[page]);
        s->keepAlive[page] = 0;
    }
    s->taken = false;
    s->pages = 0;
}

static void arrange_snapshot_take(uint64_t rootFolder, uint64_t count)
{
    SBCIconSnapshot *s = &gArrangeSnapshot;
    arrange_snapshot_release();
    if (count == 0 || count > SBC_PAGE_VIEW_CACHE_MAX) return;
    uint32_t total = 0;
    for (uint64_t page = 0; page < count; page++) {
        s->start[page] = total;
        int room = SBC_SNAPSHOT_MAX_ICONS - (int)total;
        if (room > SBC_SNAPSHOT_PAGE_MAX) room = SBC_SNAPSHOT_PAGE_MAX;
        int n = page_icon_pointers(page_model_at(rootFolder, page),
                                   s->icons + total, room, &s->keepAlive[page]);
        if (n < 0) {
            printf("[SBC:ARRANGE] page[%llu] unreadable before the arrange; dropped-icon check off for this run\n",
                   page);
            arrange_snapshot_release();
            return;
        }
        total += (uint32_t)n;
    }
    s->start[count] = total;
    s->pages = count;
    s->taken = true;
}

// Appends an icon that is on no page to the first page from `fromPage` on
// with room below its target; the last page takes it regardless (its grid is
// grown first). Verified by looking for the icon, not by count.
static bool put_icon_back_on_a_page(uint64_t rootFolder, uint64_t count, uint64_t fromPage,
                                    uint64_t icon, int firstPageIcons, int otherPageIcons,
                                    uint64_t *landedPage)
{
    for (uint64_t page = fromPage; page < count; page++) {
        bool last = page + 1 >= count;
        uint64_t model = page_model_at(rootFolder, page);
        uint64_t n = icon_array_count_transient(model);
        if (n == UINT64_MAX) continue;
        uint64_t target = (uint64_t)(page == 0 ? firstPageIcons : otherPageIcons);
        if (!last && n >= target) continue;
        uint64_t cells = model_grid_cells(model, NULL);
        if (cells != UINT64_MAX && n >= cells) {
            if (!last) continue;
            bool grown = grow_model_grid_to_fit(model, n + 1, page);
            reset_page_view_cache(rootFolder);
            if (!grown) return false;
            model = page_model_at(rootFolder, page);
        }
        if (!r_is_objc_ptr(model)) continue;
        insert_icon_into_model(model, n, icon);
        wait_for_page_count(rootFolder, page, n + 1);
        int landed = model_contains_icon(page_model_at(rootFolder, page), icon);
        if (landed == 1) {
            if (landedPage) *landedPage = page;
            return true;
        }
        // Unreadable: the insert may have run; a second one could duplicate it.
        if (landed < 0) return false;
    }
    return false;
}

// Returns how many icons are still on no page afterwards.
static int arrange_restore_dropped_icons(uint64_t rootFolder, uint64_t count,
                                         int firstPageIcons, int otherPageIcons)
{
    SBCIconSnapshot *s = &gArrangeSnapshot;
    if (!s->taken || count == 0 || count > SBC_PAGE_VIEW_CACHE_MAX) return 0;

    NSMutableSet<NSNumber *> *present = [NSMutableSet set];
    static uint64_t pageIcons[SBC_SNAPSHOT_PAGE_MAX];
    for (uint64_t page = 0; page < count; page++) {
        int n = page_icon_pointers(page_model_at(rootFolder, page),
                                   pageIcons, SBC_SNAPSHOT_PAGE_MAX, NULL);
        if (n < 0) {
            printf("[SBC:ARRANGE] page[%llu] unreadable after the arrange; dropped-icon check skipped\n",
                   page);
            return 0;
        }
        for (int i = 0; i < n; i++) [present addObject:@(pageIcons[i])];
    }

    int restored = 0, missing = 0;
    for (uint64_t from = 0; from < s->pages; from++) {
        for (uint32_t i = s->start[from]; i < s->start[from + 1]; i++) {
            uint64_t icon = s->icons[i];
            if (!r_is_objc_ptr(icon) || [present containsObject:@(icon)]) continue;
            // Confirm against every page before touching anything: putting
            // back an icon that is still on a page would duplicate it.
            int found = 0;
            for (uint64_t page = 0; page < count && found == 0; page++) {
                found = model_contains_icon(page_model_at(rootFolder, page), icon);
            }
            if (found != 0) continue;
            NSString *bundleID = icon_bundle_id(icon);
            const char *name = bundleID.length ? bundleID.UTF8String : "an icon that is not an app";
            uint64_t landed = 0;
            if (put_icon_back_on_a_page(rootFolder, count, from, icon,
                                        firstPageIcons, otherPageIcons, &landed)) {
                printf("[SBC:ARRANGE] %s fell off page[%llu] during the arrange; put back on page[%llu]\n",
                       name, from, landed);
                restored++;
            } else {
                printf("[SBC:ARRANGE] %s fell off page[%llu] during the arrange and could not be put back; "
                       "it returns after a respring\n", name, from);
                missing++;
            }
        }
    }
    if (restored || missing) {
        printf("[SBC:ARRANGE] dropped-icon check: %d put back, %d still missing\n", restored, missing);
    }
    return missing;
}

static int rebalance_page_models(uint64_t rootFolder, uint64_t count,
                                 int firstPageIcons, int otherPageIcons)
{
    reset_page_view_cache(rootFolder);
    if (count > SBC_PAGE_VIEW_CACHE_MAX) count = SBC_PAGE_VIEW_CACHE_MAX;

    // One count pass serves both the remembered-page step and the decision
    // whether anything will move at all. A run that finds every page on its
    // target moves nothing and skips the icon snapshot.
    uint64_t counts[SBC_PAGE_VIEW_CACHE_MAX];
    bool countsOK = true, balanced = true;
    for (uint64_t page = 0; page < count; page++) {
        counts[page] = icon_array_count_transient(page_model_at(rootFolder, page));
        if (counts[page] == UINT64_MAX) {
            countsOK = false;
            break;
        }
        uint64_t target = (uint64_t)(page == 0 ? firstPageIcons : otherPageIcons);
        if (page + 1 < count && counts[page] != target) balanced = false;
    }
    if (!countsOK || !balanced) arrange_snapshot_take(rootFolder, count);

    int returned = countsOK
        ? return_overflow_to_remembered_pages(rootFolder, count, firstPageIcons,
                                              otherPageIcons, counts)
        : 0;
    int moved = rebalance_impl(rootFolder, count, firstPageIcons, otherPageIcons, true);
    int missing = arrange_restore_dropped_icons(rootFolder, count,
                                                firstPageIcons, otherPageIcons);
    arrange_snapshot_release();
    if (moved < 0) return moved;
    if (missing > 0) return -1;
    remember_page_layout(rootFolder, count);
    return moved + returned;
}

static bool arrange_homescreen_pages(uint64_t iconCtrl, int preferredCols,
                                     int firstPageIcons, int otherPageIcons)
{
    uint64_t mgr = try_msg0(iconCtrl, "iconManager");
    uint64_t rootFolder = try_msg0(mgr, "rootFolderController");
    if (!r_is_objc_ptr(rootFolder) ||
        !r_responds(rootFolder, "iconListViewCount") ||
        !r_responds(rootFolder, "iconListViewAtIndex:")) {
        printf("[SBC:ARRANGE] page list accessors unavailable\n");
        return false;
    }

    uint64_t count = r_msg2(rootFolder, "iconListViewCount", 0, 0, 0, 0);
    if (!r_last_call_ok()) {
        printf("[SBC:ARRANGE] page count unavailable\n");
        return false;
    }
    uint64_t limit = count < 64 ? count : 64;
    int changed = 0;
    bool capacityUnknown = false;
    for (uint64_t i = 0; i < limit; i++) {
        uint64_t listView = r_msg2(rootFolder, "iconListViewAtIndex:", i, 0, 0, 0);
        if (!r_last_call_ok()) {
            printf("[SBC:ARRANGE] page[%llu] list view reply lost\n", i);
            capacityUnknown = true;
            continue;
        }
        if (!r_is_objc_ptr(listView)) {
            printf("[SBC:ARRANGE] page[%llu] list view unavailable — skipped\n", i);
            continue;
        }
        char tag[32];
        snprintf(tag, sizeof(tag), "page[%llu]", i);
        int desired = i == 0 ? firstPageIcons : otherPageIcons;
        SBCCapacityResult r = set_page_icon_capacity(listView, desired, preferredCols, tag);
        if (r == SBCCapacityConfirmed) changed++;
        else if (r == SBCCapacityUnknown) capacityUnknown = true;
        // Unsupported: this page keeps its grid and is skipped, as before.
    }
    // Only an UNKNOWN outcome stops the arrange (it can't rebalance on top of
    // a state it can't see). A page that simply can't take the capacity is
    // skipped, as it always was -- failing the whole arrange for it reported
    // failure after the other pages had already been changed.
    if (capacityUnknown || changed == 0) {
        printf("[SBC:ARRANGE] capacity step %s changed=%d pages=%llu\n",
               capacityUnknown ? "had a lost reply" : "changed no page", changed, limit);
        return false;
    }

    // Grid changes can rebuild SBIconListView and its model. Never reuse the
    // raw pointers captured before setGridSize:/setNeedsLayout.
    usleep(100000);
    mgr = try_msg0(iconCtrl, "iconManager");
    rootFolder = try_msg0(mgr, "rootFolderController");
    if (!r_is_objc_ptr(rootFolder)) {
        printf("[SBC:ARRANGE] root folder disappeared after capacity update\n");
        return false;
    }
    count = r_msg2_main(rootFolder, "iconListViewCount", 0, 0, 0, 0);
    if (!r_last_main_ok()) {
        printf("[SBC:ARRANGE] refreshed page count unavailable\n");
        return false;
    }
    limit = count < 64 ? count : 64;
    // The rebalance is by far the most expensive part of an SBC apply -- each
    // icon move is a sequence of synchronous main-thread RemoteCalls. Report the
    // real cost rather than leaving it to be guessed at.
    r_perf_reset();
    // Cache the icon-list mutation selectors for the arrange: every page model is
    // the same class, so probing removeIcon:/insertIcon:atIndex: support once and
    // reusing it saves ~5 remote round trips per icon move. Scoped to the arrange
    // via gIconCapsCached so the dock path keeps probing per call.
    reset_icon_mutation_caps();
    gIconCapsCached = true;
    int moved = rebalance_page_models(rootFolder, limit,
                                      firstPageIcons, otherPageIcons);
    gIconCapsCached = false;
    r_perf_report("SBC arrange rebalance");

    // Trigger visual refresh only after all reads and mutations are finished.
    // Running this inside the capacity loop can asynchronously replace the
    // page models and icon arrays while the arranger is still using them.
    mgr = try_msg0(iconCtrl, "iconManager");
    rootFolder = try_msg0(mgr, "rootFolderController");
    if (r_is_objc_ptr(rootFolder)) {
        uint64_t refreshedCount = r_msg2_main(
            rootFolder, "iconListViewCount", 0, 0, 0, 0);
        uint64_t refreshedLimit = refreshedCount < 64 ? refreshedCount : 64;
        int canLayout = -1;   // every page's list view is the same class: probe once
        for (uint64_t i = 0; i < refreshedLimit; i++) {
            uint64_t listView = r_msg2_main(
                rootFolder, "iconListViewAtIndex:", i, 0, 0, 0);
            if (!r_last_main_ok() || !r_is_objc_ptr(listView)) {
                printf("[SBC:ARRANGE] refreshed page[%llu] unavailable\n", i);
                return false;
            }
            if (canLayout < 0) canLayout = r_responds(listView, "setNeedsLayout") ? 1 : 0;
            // Fire-and-forget, as in patch_dock: one round trip instead of
            // an NSInvocation build per page.
            if (canLayout) {
                r_perform_main(listView, r_sel("setNeedsLayout"), 0, false);
            }
        }
    }
    printf("[SBC:ARRANGE] pages=%llu capacities=%d moved=%d first=%d others=%d\n",
           limit, changed, moved, firstPageIcons, otherPageIcons);
    return changed > 0 && moved >= 0;
}

bool sbcustomizer_apply_in_session(int dockIcons, int hsCols, int hsRows, bool hideLabels,
                                   bool arrangePages, int firstPageIcons, int otherPageIcons,
                                   bool autoDockApp, const char *dockAppBundleID)
{
    // The shared Objective-C helper normally leaves 50 ms after every
    // message. Page redistribution can issue hundreds of synchronous
    // main-thread messages, turning that safety delay into a long pause.
    // These calls already wait for main-thread completion. Avoid adding a
    // settle delay to every selector lookup and message in a redistribution;
    // mutation verification below provides the required synchronization.
    // (The fixed 50 ms sleeps that used to sit between the property gets/sets
    // in patch_dock / patch_homescreen_grid were the same delay hard-coded;
    // those calls are synchronous too, so they are gone.)
    uint32_t oldSettleUS = r_settle_us(0);
    dockIcons = clamp(dockIcons, 4, 7);
    hsCols    = clamp(hsCols,    3, 7);
    hsRows    = clamp(hsRows,    4, 8);
    firstPageIcons = clamp(firstPageIcons, 12, 49);
    otherPageIcons = clamp(otherPageIcons, 12, 49);
    printf("[SBC] === entry === dock=%d hs=%dx%d hideLabels=%d arrange=%d first=%d others=%d autoDock=%d bundle=%s\n",
           dockIcons, hsCols, hsRows, hideLabels,
           arrangePages, firstPageIcons, otherPageIcons, autoDockApp,
           dockAppBundleID ?: "");

    bool ok = false;
    do {
        usleep(100000);
        uint64_t cls = r_class("SBIconController");
        if (!cls) { printf("[SBC] SBIconController missing\n"); break; }

        uint64_t iconCtrl = r_msg2(cls, "sharedInstance", 0, 0, 0, 0);
        if (!iconCtrl) { printf("[SBC] +sharedInstance nil\n"); break; }
        printf("[SBC] iconCtrl=0x%llx\n", iconCtrl);

        bool dockOK = patch_dock(iconCtrl, dockIcons);
        bool dockAppOK = true;
        if (autoDockApp && dockIcons > 4) {
            dockAppOK = auto_add_app_to_dock(iconCtrl, dockIcons, dockAppBundleID);
        } else if (autoDockApp) {
            printf("[SBC:DOCKAPP] deferred until Dock capacity is above four\n");
        }
        bool gridOK = patch_homescreen_grid(iconCtrl, hsCols, hsRows, hideLabels);
        bool arrangeOK = true;
        if (arrangePages) {
            arrangeOK = arrange_homescreen_pages(
                iconCtrl, hsCols, firstPageIcons, otherPageIcons);
        }
        // NOTE: label hiding for iOS 17 is applied as the LAST home-screen step
        // (after RUN 5 / HSSCALE) via sbcustomizer_hide_home_labels_in_session(),
        // so our own relayout can't undo it. The provider-config setShowsLabels:
        // in patch_homescreen_grid still runs (the working lever on iOS 18).
        // Applied only when the dock and the grid each verifiably took the
        // new size: a run where every setter was missing or lost stays
        // pending instead of being marked applied.
        ok = dockOK && gridOK && arrangeOK && dockAppOK;
        if (!dockOK || !gridOK)
            printf("[SBC] layout not confirmed: dock=%d grid=%d\n", dockOK, gridOK);
    } while (0);

    r_settle_us(oldSettleUS);
    return ok;
}

bool sbcustomizer_apply(int dockIcons, int hsCols, int hsRows, bool hideLabels,
                        bool arrangePages, int firstPageIcons, int otherPageIcons,
                        bool autoDockApp, const char *dockAppBundleID)
{
    if (init_remote_call("SpringBoard", false) != 0) {
        printf("[SBC] init_remote_call(SpringBoard) failed\n");
        return false;
    }

    bool ok = sbcustomizer_apply_in_session(dockIcons, hsCols, hsRows, hideLabels,
                                            arrangePages, firstPageIcons, otherPageIcons,
                                            autoDockApp, dockAppBundleID);
    destroy_remote_call();
    return ok;
}
