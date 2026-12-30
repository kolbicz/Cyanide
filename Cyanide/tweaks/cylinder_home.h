//
//  cylinder_home.h
//  Cyanide
//
//  Finding the home screen and keeping its icons built. Written for Cylinder
//  (cylinder.m) and shared with Circle Icons.
//

#ifndef cylinder_home_h
#define cylinder_home_h

#import <stdbool.h>
#import <stdint.h>

typedef struct {
    uint64_t folderView, scrollView, layer;
    double screenHeight;
} CylHome;

int cyl_find_homes(CylHome *homes, int cap);

// Keeps the icons of every page built, also those off screen. The array this
// returns has one assertion per page and is owned by the caller; the pages only
// know them weakly. 0 if a page doesn't take one.
uint64_t cyl_show_all_icons(const CylHome *home, const char *reason);
// Back to only the columns on screen.
void cyl_show_usual_icons(const CylHome *home, uint64_t shown);

// [obj sel:a0 :a1], and the same on the main thread. 0 for a nil object.
uint64_t cyl_send(uint64_t obj, const char *sel, uint64_t a0, uint64_t a1);
uint64_t cyl_main(uint64_t obj, const char *sel, uint64_t a0, uint64_t a1);
// [obj valueForKey:key] and [obj setValue:value forKey:key] on the main thread.
uint64_t cyl_get(uint64_t obj, const char *key);
bool cyl_set(uint64_t obj, const char *key, uint64_t value);
uint64_t cyl_number(double value);
// [array filteredArrayUsingPredicate:condition] on the main thread.
uint64_t cyl_filtered(uint64_t array, const char *condition);

#endif /* cylinder_home_h */
