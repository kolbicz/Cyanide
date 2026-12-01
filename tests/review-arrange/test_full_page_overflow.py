#!/usr/bin/env python3
"""Arrange Pages against a page list that drops icons, compiled from the real source.

SpringBoard keeps a page list within its grid: an icon inserted into a full
page makes the page drop ("bounce") its trailing icons. Its folder code puts
those on the next page; a direct insertIcon:atIndex: on the list model, which
is what the arrange does, loses them until the next respring. The Dec 2026 log
showed it as page[1] 28 -> 25, page[2] 25 -> 25, moved=3, no failed move, and
three apps on no page afterwards.

The page-rebalance code is extracted from sbcustomizer.m and run natively
against in-process stand-ins for the root folder, list views and list models.
The stand-in list model bounces on insert as described above; that behaviour
is this test's reading of SpringBoard, taken from the logs and from the
method names in SpringBoardHome (-[SBIconListModel
_checkAndRemoveBouncedIconsAfterChangeToIcons:...]). Nothing here touches a
device or a real SpringBoard.
"""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "Cyanide/tweaks/sbcustomizer.m"

PRELUDE = r'''
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdio.h>
#import <string.h>
#import <unistd.h>

// ---- stand-ins for the RemoteCall Objective-C helpers: plain local sends ----
static bool r_is_objc_ptr(uint64_t p) { return p != 0; }
static bool r_last_main_ok(void) { return true; }
static bool r_last_call_ok(void) { return true; }
static bool r_responds(uint64_t obj, const char *selName) {
    return obj && [(id)obj respondsToSelector:sel_registerName(selName)];
}
static uint64_t r_msg2(uint64_t obj, const char *selName,
                       uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) {
    if (!obj) return 0;
    typedef uint64_t (*Send)(id, SEL, uint64_t, uint64_t, uint64_t, uint64_t);
    return ((Send)objc_msgSend)((id)obj, sel_registerName(selName), a0, a1, a2, a3);
}
static uint64_t r_msg2_main(uint64_t obj, const char *selName,
                            uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) {
    return r_msg2(obj, selName, a0, a1, a2, a3);
}
static void r_release(uint64_t obj) { if (obj) [(id)obj release]; }
static int r_array_items_of_class(uint64_t array, uint64_t cls, uint64_t *out, int cap) {
    int n = 0;
    for (id item in (NSArray *)array) { if (n < cap) out[n++] = (uint64_t)item; }
    return n;
}
static bool r_read_nsstring(uint64_t str, char *out, size_t outLen) {
    const char *s = [(NSString *)str UTF8String];
    if (!s || !outLen) return false;
    strlcpy(out, s, outLen);
    return out[0] != 0;
}

// ---- stand-ins for SpringBoard's objects ----
@interface FakeIcon : NSObject
@property (nonatomic, copy) NSString *bundleIdentifier;
@end
@implementation FakeIcon
- (id)application { return self; }
- (void)dealloc { [_bundleIdentifier release]; [super dealloc]; }
@end

@interface FakeListModel : NSObject
@property (nonatomic, retain) NSMutableArray *store;
@property (nonatomic) uint64_t grid;          // rows << 16 | columns
@property (nonatomic) uint64_t hiddenLimit;   // 0, or fewer icons than the grid says (a widget's cells)
@property (nonatomic, retain) NSMutableArray *bounced;
@end
@implementation FakeListModel
- (id)init { if ((self = [super init])) { _store = [NSMutableArray new]; _bounced = [NSMutableArray new]; } return self; }
- (NSArray *)icons { return [[_store copy] autorelease]; }
- (uint64_t)gridSize { return _grid; }
- (void)setGridSize:(uint64_t)grid { _grid = grid; }   // a grid change alone drops nothing
- (uint64_t)capacity {
    uint64_t cells = (_grid & 0xffff) * ((_grid >> 16) & 0xffff);
    return _hiddenLimit && _hiddenLimit < cells ? _hiddenLimit : cells;
}
- (void)removeIcon:(id)icon { [_store removeObjectIdenticalTo:icon]; }
// What the arrange gets wrong when it ignores it: the trailing icons that no
// longer fit leave the list. SpringBoard returns them; nothing here keeps them
// on a page.
- (id)insertIcon:(id)icon atIndex:(uint64_t)index {
    if (index > _store.count) index = _store.count;
    [_store insertObject:icon atIndex:index];
    NSMutableArray *out = [NSMutableArray array];
    while (_store.count > [self capacity]) {
        id last = [_store lastObject];
        [out addObject:last];
        [_bounced addObject:last];
        [_store removeLastObject];
    }
    return out;
}
@end

@interface FakeListView : NSObject
@property (nonatomic, retain) FakeListModel *model;
@end
@implementation FakeListView
@end

@interface FakeRootFolder : NSObject
@property (nonatomic, retain) NSMutableArray *views;
@end
@implementation FakeRootFolder
- (uint64_t)iconListViewCount { return _views.count; }
- (id)iconListViewAtIndex:(uint64_t)index { return index < _views.count ? _views[index] : nil; }
@end

static NSMutableArray *gAllIcons;

static FakeRootFolder *make_root(NSArray<NSNumber *> *counts, int first, int others, int columns)
{
    FakeRootFolder *root = [FakeRootFolder new];
    root.views = [NSMutableArray array];
    gAllIcons = [NSMutableArray new];
    for (NSUInteger page = 0; page < counts.count; page++) {
        FakeListView *view = [FakeListView new];
        view.model = [FakeListModel new];
        // The capacity step has already run: every page's grid is its target.
        int target = page == 0 ? first : others;
        view.model.grid = ((uint64_t)(target / columns) << 16) | (uint64_t)columns;
        for (int i = 0; i < counts[page].intValue; i++) {
            FakeIcon *icon = [FakeIcon new];
            icon.bundleIdentifier = [NSString stringWithFormat:@"app.p%lu.i%d", (unsigned long)page, i];
            [view.model.store addObject:icon];
            [gAllIcons addObject:icon];
        }
        [root.views addObject:view];
    }
    return root;
}

static NSArray<NSString *> *page_ids(FakeRootFolder *root, NSUInteger page)
{
    return [[(FakeListView *)root.views[page] model].store valueForKey:@"bundleIdentifier"];
}

static void require_condition(BOOL condition, NSString *message)
{
    if (condition) return;
    fprintf(stderr, "arrange test failed: %s\n", message.UTF8String);
    exit(1);
}

// Every icon is on exactly one page.
static void require_all_icons_once(FakeRootFolder *root, NSString *what)
{
    NSCountedSet *seen = [NSCountedSet set];
    for (FakeListView *view in root.views) for (id icon in view.model.store) [seen addObject:[NSValue valueWithPointer:icon]];
    for (FakeIcon *icon in gAllIcons) {
        NSUInteger n = [seen countForObject:[NSValue valueWithPointer:icon]];
        require_condition(n == 1, [NSString stringWithFormat:@"%@: %@ is on %lu page(s)",
                                   what, icon.bundleIdentifier, (unsigned long)n]);
    }
}
'''

CASES = r'''
int main(void)
{
    @autoreleasepool {
        NSString *domain = NSProcessInfo.processInfo.processName;
        [NSUserDefaults.standardUserDefaults removePersistentDomainForName:domain];

        // 0. The stand-in really behaves like the logs: a direct insert into a
        //    full page drops that page's last icon and the count stays put.
        {
            FakeRootFolder *root = make_root(@[@20, @25], 20, 25, 5);
            FakeListModel *full = [(FakeListView *)root.views[1] model];
            FakeIcon *extra = [FakeIcon new];
            extra.bundleIdentifier = @"app.extra";
            [full insertIcon:extra atIndex:0];
            require_condition(full.store.count == 25, @"a full page keeps its count");
            require_condition(full.bounced.count == 1, @"a full page drops one icon per insert");
        }

        // 1. The Dec 2026 run: page[1] 28, every later page but the last full.
        {
            FakeRootFolder *root = make_root(@[@20, @28, @25, @25, @25, @25, @19], 20, 25, 5);
            NSArray *page1Before = page_ids(root, 1);
            NSArray *page2Before = page_ids(root, 2);
            NSArray *page5Before = page_ids(root, 5);
            int moved = rebalance_page_models((uint64_t)root, 7, 20, 25);
            require_condition(moved >= 0, @"dec run: the arrange must succeed");
            require_all_icons_once(root, @"dec run");
            NSArray *want = @[@20, @25, @25, @25, @25, @25, @22];
            for (NSUInteger page = 0; page < 7; page++) {
                require_condition(page_ids(root, page).count == [want[page] unsignedIntegerValue],
                                  [NSString stringWithFormat:@"dec run: page %lu count", (unsigned long)page]);
                require_condition([(FakeListView *)root.views[page] model].bounced.count == 0,
                                  [NSString stringWithFormat:@"dec run: page %lu dropped an icon", (unsigned long)page]);
            }
            // The overflow block keeps its order and goes to the front of the
            // next page; each later page passes its own last three on.
            NSArray *page2 = page_ids(root, 2);
            require_condition([[page2 subarrayWithRange:NSMakeRange(0, 3)]
                               isEqualToArray:[page1Before subarrayWithRange:NSMakeRange(25, 3)]],
                              @"dec run: page 1's last three lead page 2, in order");
            require_condition([[page2 subarrayWithRange:NSMakeRange(3, 22)]
                               isEqualToArray:[page2Before subarrayWithRange:NSMakeRange(0, 22)]],
                              @"dec run: page 2 keeps its first 22 behind them");
            require_condition([[page_ids(root, 6) subarrayWithRange:NSMakeRange(0, 3)]
                               isEqualToArray:[page5Before subarrayWithRange:NSMakeRange(22, 3)]],
                              @"dec run: page 5's last three lead the last page, in order");
        }

        // 2. No page after the overflowing one has room: the last page's grid
        //    is grown before the icons arrive.
        {
            FakeRootFolder *root = make_root(@[@20, @28, @25], 20, 25, 5);
            int moved = rebalance_page_models((uint64_t)root, 3, 20, 25);
            require_condition(moved >= 0, @"full last page: the arrange must succeed");
            require_all_icons_once(root, @"full last page");
            FakeListModel *last = [(FakeListView *)root.views[2] model];
            require_condition(last.store.count == 28, @"full last page: holds the overflow");
            require_condition([last capacity] >= 28, @"full last page: grid grown to fit");
            require_condition(last.bounced.count == 0, @"full last page: nothing dropped");
        }

        // 3. A page two steps over its target cascades without a drop.
        {
            FakeRootFolder *root = make_root(@[@20, @30, @27, @25, @10], 20, 25, 5);
            int moved = rebalance_page_models((uint64_t)root, 5, 20, 25);
            require_condition(moved >= 0, @"double overflow: the arrange must succeed");
            require_all_icons_once(root, @"double overflow");
            NSArray *want = @[@20, @25, @25, @25, @17];
            for (NSUInteger page = 0; page < 5; page++) {
                require_condition(page_ids(root, page).count == [want[page] unsignedIntegerValue],
                                  [NSString stringWithFormat:@"double overflow: page %lu count", (unsigned long)page]);
            }
        }

        // 4. Safety net: a page that holds fewer icons than its grid says (a
        //    widget's cells) drops icons no count could predict. The run may
        //    report failure, but every icon must be back on a page.
        {
            FakeRootFolder *root = make_root(@[@20, @28, @22, @25, @10], 20, 25, 5);
            [(FakeListView *)root.views[2] model].hiddenLimit = 23;
            rebalance_page_models((uint64_t)root, 5, 20, 25);
            require_condition([(FakeListView *)root.views[2] model].bounced.count > 0,
                              @"safety net: the case must actually drop icons");
            require_all_icons_once(root, @"safety net");
        }

        // 5. Balanced pages: nothing moves and nothing is touched.
        {
            FakeRootFolder *root = make_root(@[@20, @25, @25, @12], 20, 25, 5);
            NSArray *before = page_ids(root, 1);
            int moved = rebalance_page_models((uint64_t)root, 4, 20, 25);
            require_condition(moved == 0, @"balanced: nothing to move");
            require_condition([page_ids(root, 1) isEqualToArray:before], @"balanced: order untouched");
            require_all_icons_once(root, @"balanced");
        }

        // 6. Short pages are still filled from later ones.
        {
            FakeRootFolder *root = make_root(@[@20, @20, @0, @25, @9], 20, 25, 5);
            int moved = rebalance_page_models((uint64_t)root, 5, 20, 25);
            require_condition(moved >= 0, @"fill: the arrange must succeed");
            require_all_icons_once(root, @"fill");
            require_condition(page_ids(root, 1).count == 25 && page_ids(root, 2).count == 25,
                              @"fill: short pages filled");
        }

        [NSUserDefaults.standardUserDefaults removePersistentDomainForName:domain];
    }
    return 0;
}
'''


def extract(source: str, start: str, end: str) -> str:
    a = source.index(start)
    return source[a:source.index(end, a)]


class FullPageOverflowTests(unittest.TestCase):
    def test_no_icon_leaves_the_pages(self):
        source = SOURCE.read_text()
        mutation = extract(source, "static bool gIconCapsCached = false;",
                           "static uint64_t icon_array_count(uint64_t model);")
        rebalance = extract(source, "static uint64_t icon_array_count_transient(uint64_t model)\n{",
                            "static bool arrange_homescreen_pages(")
        harness = PRELUDE + mutation + rebalance + CASES
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "arrange_harness.m"
            exe = Path(tmp) / "arrange_harness"
            src.write_text(harness)
            subprocess.run(
                ["xcrun", "--sdk", "macosx", "clang", "-fno-objc-arc",
                 "-Wno-unused-function", "-Wno-unused-variable",
                 "-framework", "Foundation", str(src), "-o", str(exe)],
                check=True,
            )
            result = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout[-4000:])


if __name__ == "__main__":
    unittest.main()
