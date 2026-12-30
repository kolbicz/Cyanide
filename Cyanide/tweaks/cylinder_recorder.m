//
//  cylinder_recorder.m
//  Cyanide
//
//  See cylinder_recorder.h.
//
//  The scripts are Cylinder's own (CylinderScripts.json, MIT, by the authors
//  named in it) and see what they see there: a page and its icons that they can
//  rotate, translate, scale and fade. Here those are layers that are on no
//  screen. The rules of each call follow Cylinder-Reborn's lua_UIView.m.
//
//  A script is run for every CYL_STEPS-th of a slow swipe to the next page.
//  Then only the keyframes that are needed are kept: straight stretches become
//  two, and where a script jumps there is a clean cut.
//

#import "cylinder_recorder.h"
#import "cylinder_effects.h"
#import <UIKit/UIKit.h>
#import "cylinder_lua/lua.h"
#import "cylinder_lua/lauxlib.h"
#import "cylinder_lua/lualib.h"

// Even, so that "in place" is one of the steps.
#define CYL_STEPS 1024
// How far, in points, a corner may be from where the script put it.
#define CYL_TOLERANCE 0.3
// More than this in one step (under a point of scrolling) is a jump.
#define CYL_JUMP 8.0
#define CYL_ALPHA_TOLERANCE 0.01
#define CYL_ALPHA_JUMP 0.2
#define CYL_INVISIBLE 0.004
// A first frame of a swipe this long, in points, for scripts that want speed.
#define CYL_FIRST_MOVE 12.0

@implementation CylTrack @end
@implementation CylRecording @end

#pragma mark - The list of effects

static NSDictionary<NSString *, NSString *> *cyl_scripts(void)
{
    static NSDictionary *scripts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [NSBundle.mainBundle pathForResource:@"CylinderScripts" ofType:@"json"];
        NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
        NSDictionary *file = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        scripts = [file isKindOfClass:NSDictionary.class] ? file[@"scripts"] : nil;
        if (![scripts isKindOfClass:NSDictionary.class]) scripts = @{};
    });
    return scripts;
}

NSArray<NSString *> *cyl_all_effects(void)
{
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (int i = 0; i < CYL_COUNT; i++) [names addObject:@(kCylEffects[i].name)];
    NSMutableArray<NSString *> *scripted = [NSMutableArray array];
    for (NSString *name in cyl_scripts())
        if (name.pathComponents.count == 2) [scripted addObject:name];   // not the shared includes
    [names addObjectsFromArray:[scripted sortedArrayUsingSelector:@selector(localizedStandardCompare:)]];
    return names;
}

NSString *cyl_effect_title(NSString *effect) { return effect.lastPathComponent; }

NSString *cyl_effect_author(NSString *effect)
{
    return effect.pathComponents.count > 1 ? effect.pathComponents.firstObject : @"Cyanide";
}

#pragma mark - What a script sees

typedef struct CylStage CylStage;
typedef struct CylEntry CylEntry;
typedef struct { bool isLayer; CylEntry *entry; } CylHandle;

struct CylEntry {
    __unsafe_unretained CALayer *layer;
    CGPoint home;               // where it is at rest
    double alpha;
    bool touched;               // ever, by any step
    CylHandle view, layerHandle;
    CylStage *stage;
    long row, column;
};

struct CylStage {
    CylGeometry geometry;
    CylEntry page;
    CylEntry *icons;
    NSUInteger count;
    double eye;                 // PERSPECTIVE_DISTANCE
};

static CylHandle *cyl_handle(lua_State *L, int index)
{
    CylHandle *handle = lua_islightuserdata(L, index) ? lua_touserdata(L, index) : NULL;
    if (!handle) luaL_error(L, "first argument must be a view");
    return handle;
}

static double cyl_finite(lua_State *L, double value)
{
    if (!isfinite(value)) luaL_error(L, "not a finite number");
    return value;
}

static void cyl_set_transform(CylEntry *entry, CATransform3D transform)
{
    entry->layer.transform = transform;
    entry->touched = true;
}

static int cyl_push_transform(lua_State *L, CATransform3D transform)
{
    const CGFloat *m = (const CGFloat *)&transform;
    lua_createtable(L, 16, 0);
    for (int i = 0; i < 16; i++) { lua_pushnumber(L, m[i]); lua_rawseti(L, -2, i + 1); }
    return 1;
}

static int cyl_rotate(lua_State *L)
{
    CylEntry *entry = cyl_handle(L, 1)->entry;
    double pitch = 0, yaw = 0, roll = 1;
    if (lua_isnumber(L, 3)) {
        pitch = lua_tonumber(L, 3);
        yaw = luaL_optnumber(L, 4, 0);
        roll = luaL_optnumber(L, 5, 0);
    }
    CATransform3D t = entry->layer.transform;
    if (fabs(pitch) > 0.01 || fabs(yaw) > 0.01) t.m34 = -1 / entry->stage->eye;
    cyl_set_transform(entry, CATransform3DRotate(t, cyl_finite(L, lua_tonumber(L, 2)), cyl_finite(L, pitch),
                                                 cyl_finite(L, yaw), cyl_finite(L, roll)));
    return 0;
}

static int cyl_translate(lua_State *L)
{
    CylEntry *entry = cyl_handle(L, 1)->entry;
    double z = cyl_finite(L, lua_tonumber(L, 4));
    CATransform3D t = entry->layer.transform;
    CGFloat m34 = t.m34;
    if (fabs(z) > 0.01) t.m34 = -1 / entry->stage->eye;
    t = CATransform3DTranslate(t, cyl_finite(L, lua_tonumber(L, 2)), cyl_finite(L, lua_tonumber(L, 3)), z);
    t.m34 = m34;
    cyl_set_transform(entry, t);
    return 0;
}

static int cyl_scale(lua_State *L)
{
    CylEntry *entry = cyl_handle(L, 1)->entry;
    double x = cyl_finite(L, lua_tonumber(L, 2));
    double y = lua_isnumber(L, 3) ? cyl_finite(L, lua_tonumber(L, 3)) : x;
    double z = lua_isnumber(L, 4) ? cyl_finite(L, lua_tonumber(L, 4)) : 1;
    CATransform3D t = entry->layer.transform;
    CGFloat m34 = t.m34;
    t.m34 = -1 / entry->stage->eye;
    t = CATransform3DScale(t, x, y, z);
    t.m34 = m34;
    cyl_set_transform(entry, t);
    return 0;
}

// A view's own size, whatever the scripts did to it. Taken from its frame it is
// infinite once the view is seen edge-on, which stopped the next effect.
static CGSize cyl_size(CylEntry *entry) { return entry->layer.bounds.size; }

static int cyl_center(lua_State *L)
{
    CylEntry *entry = cyl_handle(L, 1)->entry;
    CGRect frame = entry->layer.frame;
    CGSize size = cyl_size(entry);
    lua_pushnumber(L, frame.origin.x + size.width / 2);
    lua_pushnumber(L, frame.origin.y + size.height / 2);
    return 2;
}

static int cyl_number_value(lua_State *L, double value) { lua_pushnumber(L, value); return 1; }
static int cyl_integer_value(lua_State *L, long value) { lua_pushinteger(L, value); return 1; }

static int cyl_index(lua_State *L)
{
    CylHandle *handle = cyl_handle(L, 1);
    CylEntry *entry = handle->entry;
    CylStage *stage = entry->stage;
    const bool isPage = entry == &stage->page;
    if (lua_type(L, 2) == LUA_TNUMBER) {
        int whole = 0;
        lua_Integer i = lua_tointegerx(L, 2, &whole);
        if (handle->isLayer || !isPage || !whole || i < 1 || (NSUInteger)i > stage->count) return 0;
        lua_pushlightuserdata(L, &stage->icons[i - 1].view);
        return 1;
    }
    const char *key = lua_type(L, 2) == LUA_TSTRING ? lua_tostring(L, 2) : "";
#define IS(name) (strcmp(key, name) == 0)
    if (handle->isLayer) {
        if (IS("x")) return cyl_number_value(L, entry->layer.position.x);
        if (IS("y")) return cyl_number_value(L, entry->layer.position.y);
        if (IS("width")) return cyl_number_value(L, entry->layer.bounds.size.width);
        if (IS("height")) return cyl_number_value(L, entry->layer.bounds.size.height);
        if (IS("transform")) return cyl_push_transform(L, entry->layer.transform);
        return 0;
    }
    if (IS("x")) return cyl_number_value(L, entry->layer.frame.origin.x);
    if (IS("y")) return cyl_number_value(L, entry->layer.frame.origin.y);
    if (IS("width")) return cyl_number_value(L, cyl_size(entry).width);
    if (IS("height")) return cyl_number_value(L, cyl_size(entry).height);
    if (IS("alpha")) return cyl_number_value(L, entry->alpha);
    if (IS("row")) return cyl_integer_value(L, entry->row);
    if (IS("column")) return cyl_integer_value(L, entry->column);
    if (IS("layer")) { lua_pushlightuserdata(L, &entry->layerHandle); return 1; }
    lua_CFunction method = IS("rotate") ? cyl_rotate : IS("translate") ? cyl_translate : IS("scale") ? cyl_scale
                         : IS("center") ? cyl_center : NULL;
    if (method) { lua_pushcfunction(L, method); return 1; }
    if (!isPage) return 0;
    if (IS("max_icons")) return cyl_integer_value(L, stage->geometry.maxIcons);
    if (IS("max_columns")) return cyl_integer_value(L, stage->geometry.columns);
    if (IS("max_rows")) return cyl_integer_value(L, stage->geometry.rows);
    if (IS("subviews")) {
        lua_createtable(L, (int)stage->count, 0);
        for (NSUInteger i = 0; i < stage->count; i++) {
            lua_pushlightuserdata(L, &stage->icons[i].view);
            lua_rawseti(L, -2, (lua_Integer)i + 1);
        }
        return 1;
    }
    return 0;
}

static int cyl_newindex(lua_State *L)
{
    CylHandle *handle = cyl_handle(L, 1);
    CylEntry *entry = handle->entry;
    const char *key = lua_type(L, 2) == LUA_TSTRING ? lua_tostring(L, 2) : "";
    if (!handle->isLayer) {
        if (IS("alpha")) { entry->alpha = cyl_finite(L, luaL_checknumber(L, 3)); entry->touched = true; }
        return 0;
    }
    if (IS("x") || IS("y")) {
        CGPoint p = entry->layer.position;
        *(IS("x") ? &p.x : &p.y) = cyl_finite(L, luaL_checknumber(L, 3));
        entry->layer.position = p;
        entry->touched = true;
    } else if (IS("transform")) {
        CATransform3D t;
        if (!lua_istable(L, 3) || luaL_len(L, 3) != 16) return luaL_error(L, "malformed transformation matrix");
        for (int i = 0; i < 16; i++) {
            if (lua_rawgeti(L, 3, i + 1) != LUA_TNUMBER) return luaL_error(L, "malformed transformation matrix");
            ((CGFloat *)&t)[i] = cyl_finite(L, lua_tonumber(L, -1));
            lua_pop(L, 1);
        }
        cyl_set_transform(entry, t);
    }
#undef IS
    return 0;
}

static int cyl_length(lua_State *L)
{
    CylHandle *handle = cyl_handle(L, 1);
    CylEntry *entry = handle->entry;
    return cyl_integer_value(L, !handle->isLayer && entry == &entry->stage->page ? (long)entry->stage->count : 0);
}

static int cyl_next_subview(lua_State *L)
{
    lua_Integer i = luaL_checkinteger(L, 2) + 1;
    lua_pushinteger(L, i);
    lua_pushinteger(L, i);
    lua_gettable(L, 1);
    return lua_isnil(L, -1) ? 1 : 2;
}

static int cyl_subviews(lua_State *L)
{
    lua_pushcfunction(L, cyl_next_subview);
    lua_pushvalue(L, 1);
    lua_pushinteger(L, 0);
    return 3;
}

static int cyl_constant(lua_State *L) { lua_pushvalue(L, lua_upvalueindex(1)); return 1; }
static int cyl_quiet(lua_State *L) { return 0; }   // print and popup

#pragma mark - Running scripts

static int cyl_dofile(lua_State *L);

// Leaves the compiled script on the stack, in a world of its own: its globals
// are not seen by other scripts, and its dofile looks next to it.
static bool cyl_load(lua_State *L, NSString *path)
{
    NSString *source = cyl_scripts()[path];
    if (!source) { lua_pushfstring(L, "no script %s", path.UTF8String); return false; }
    NSData *text = [source dataUsingEncoding:NSUTF8StringEncoding];
    NSString *chunk = [@"=" stringByAppendingString:path];
    if (luaL_loadbufferx(L, text.bytes, text.length, chunk.UTF8String, "t") != LUA_OK) return false;
    lua_newtable(L);
    lua_newtable(L);
    lua_pushglobaltable(L);
    lua_setfield(L, -2, "__index");
    lua_setmetatable(L, -2);
    lua_pushstring(L, path.stringByDeletingLastPathComponent.UTF8String);
    lua_pushcclosure(L, cyl_dofile, 1);
    lua_setfield(L, -2, "dofile");
    lua_setupvalue(L, -2, 1);   // _ENV
    return true;
}

static int cyl_dofile(lua_State *L)
{
    bool ok;
    @autoreleasepool {
        NSString *folder = @(lua_tostring(L, lua_upvalueindex(1)));
        NSString *file = [folder stringByAppendingPathComponent:@(luaL_checkstring(L, 1))];
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (NSString *part in file.pathComponents) {
            if ([part isEqualToString:@".."]) [parts removeLastObject];
            else if (![part isEqualToString:@"."]) [parts addObject:part];
        }
        ok = cyl_load(L, [NSString pathWithComponents:parts].stringByDeletingPathExtension);
    }
    if (!ok) return lua_error(L);
    lua_call(L, 0, 1);
    return 1;
}

static lua_State *cyl_new_state(CylStage *stage)
{
    lua_State *L = luaL_newstate();
    if (!L) return NULL;
    // No io, os, package or debug: the scripts don't use them.
    static const luaL_Reg libraries[] = {
        { LUA_GNAME, luaopen_base }, { LUA_TABLIBNAME, luaopen_table },
        { LUA_STRLIBNAME, luaopen_string }, { LUA_MATHLIBNAME, luaopen_math },
    };
    for (size_t i = 0; i < sizeof(libraries) / sizeof(libraries[0]); i++) {
        luaL_requiref(L, libraries[i].name, libraries[i].func, 1);
        lua_pop(L, 1);
    }
    // One script plants its random numbers with the time. All pages need the same.
    static lua_Integer launched;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ launched = (lua_Integer)NSDate.date.timeIntervalSince1970; });
    lua_newtable(L);
    lua_pushinteger(L, launched);
    lua_pushcclosure(L, cyl_constant, 1);
    lua_setfield(L, -2, "time");
    lua_setglobal(L, "os");
    // The same "random" order every time: each page is recorded on its own.
    luaL_dostring(L, "math.randomseed(1)");
    lua_pushnil(L); lua_setglobal(L, "loadfile");
    lua_register(L, "print", cyl_quiet);
    lua_register(L, "popup", cyl_quiet);
    lua_register(L, "subviews", cyl_subviews);
    cyl_push_transform(L, CATransform3DIdentity);
    lua_setglobal(L, "BASE_TRANSFORM");
    lua_pushnumber(L, stage->eye);
    lua_setglobal(L, "PERSPECTIVE_DISTANCE");

    // Every light userdata shares this one metatable.
    lua_pushlightuserdata(L, stage);
    lua_newtable(L);
    lua_pushcfunction(L, cyl_index);    lua_setfield(L, -2, "__index");
    lua_pushcfunction(L, cyl_newindex); lua_setfield(L, -2, "__newindex");
    lua_pushcfunction(L, cyl_length);   lua_setfield(L, -2, "__len");
    lua_setmetatable(L, -2);
    lua_pop(L, 1);
    return L;
}

// One of Cyanide's own effects, from cylinder_effects.h.
static void cyl_run_own(CylStage *stage, int effect, double offset)
{
    const double w = stage->geometry.page.width, h = stage->geometry.page.height, d = -offset / w;
    const bool perIcon = kCylEffects[effect].perIcon;
    for (NSUInteger i = 0; i < (perIcon ? stage->count : 1); i++) {
        CylEntry *entry = perIcon ? &stage->icons[i] : &stage->page;
        double alpha = 1, x = perIcon ? entry->home.x - w / 2 : 0, y = perIcon ? entry->home.y - h / 2 : 0;
        CATransform3D t = cyl_transform(effect, d, x, y, w, &alpha);
        cyl_set_transform(entry, CATransform3DConcat(entry->layer.transform, t));
        entry->alpha *= alpha;
    }
}

static void cyl_reset(CylEntry *entry)
{
    entry->layer.transform = CATransform3DIdentity;
    entry->layer.position = entry->home;
    entry->alpha = 1;
}

typedef struct { int own; int function; } CylProgram;   // own effect, or -1 and a Lua function

static bool cyl_step(lua_State *L, CylStage *stage, const CylProgram *programs, NSUInteger count, double offset)
{
    cyl_reset(&stage->page);
    for (NSUInteger i = 0; i < stage->count; i++) cyl_reset(&stage->icons[i]);
    for (NSUInteger p = 0; p < count; p++) {
        if (programs[p].own >= 0) { cyl_run_own(stage, programs[p].own, offset); continue; }
        lua_rawgeti(L, LUA_REGISTRYINDEX, programs[p].function);
        lua_pushlightuserdata(L, &stage->page.view);
        lua_pushnumber(L, offset);
        lua_pushnumber(L, stage->geometry.screen.width);
        lua_pushnumber(L, stage->geometry.screen.height);
        if (lua_pcall(L, 4, 0, 0) != LUA_OK) return false;
    }
    return true;
}

#pragma mark - Choosing keyframes

typedef struct { CATransform3D *moves; float *alphas; double tolerance; } CylSamples;

// The transform about the layer's middle, with any move of the layer in it.
static CATransform3D cyl_whole(const CylEntry *entry)
{
    CGPoint p = entry->layer.position;
    return CATransform3DConcat(entry->layer.transform,
                               CATransform3DMakeTranslation(p.x - entry->home.x, p.y - entry->home.y, 0));
}

// An icon's transform followed by its page's. A page is drawn flat before it is
// turned, so the icon's depth must not reach the page's turn. It is put back
// after: it doesn't show, but it decides which icon covers which, and without it
// Core Animation can't blend an icon that is seen edge-on.
static CATransform3D cyl_on_page(CATransform3D icon, CATransform3D page, double x, double y)
{
    CATransform3D m = CATransform3DConcat(icon, CATransform3DMakeTranslation(x, y, 0));
    const CGFloat depth[4] = { m.m13, m.m23, m.m33, m.m43 };
    m.m13 = m.m23 = m.m33 = m.m43 = 0;
    m = CATransform3DConcat(m, CATransform3DConcat(page, CATransform3DMakeTranslation(-x, -y, 0)));
    m.m13 += depth[0]; m.m23 += depth[1]; m.m33 += depth[2]; m.m43 += depth[3];
    return m;
}

// Whether the middle of a layer is seen from behind.
static bool cyl_faces_away(const CATransform3D *t)
{
    return (t->m11 * (t->m22 * t->m44 - t->m42 * t->m24) - t->m21 * (t->m12 * t->m44 - t->m42 * t->m14)
            + t->m41 * (t->m12 * t->m24 - t->m22 * t->m14)) * t->m44 < 0;
}

// Core Animation takes a transform apart to blend it, which it can't do with one
// that squeezes a layer to nothing. This is as good as nothing.
static CATransform3D cyl_blendable(CATransform3D t)
{
    const double least = 1e-3;
    if (fabs(t.m11 * t.m22 - t.m12 * t.m21) < least * least) {
        if (hypot(t.m11, t.m12) < least) t.m11 += least;
        if (hypot(t.m21, t.m22) < least) t.m22 += least;
    }
    return t;
}

// How far apart two transforms put the corners of a layer.
static double cyl_apart(const CATransform3D *a, const CATransform3D *b, CGSize size)
{
    double most = 0;
    for (int c = 0; c < 4; c++) {
        const double x = (c & 1 ? .5 : -.5) * size.width, y = (c & 2 ? .5 : -.5) * size.height;
        const double wa = fmax(0.05, x * a->m14 + y * a->m24 + a->m44), wb = fmax(0.05, x * b->m14 + y * b->m24 + b->m44);
        const double dx = (x * a->m11 + y * a->m21 + a->m41) / wa - (x * b->m11 + y * b->m21 + b->m41) / wb;
        const double dy = (x * a->m12 + y * a->m22 + a->m42) / wa - (x * b->m12 + y * b->m22 + b->m42) / wb;
        most = fmax(most, dx * dx + dy * dy);
    }
    return sqrt(most);
}

static CATransform3D cyl_between(const CATransform3D *a, const CATransform3D *b, double part)
{
    CATransform3D r;
    for (int i = 0; i < 16; i++)
        ((CGFloat *)&r)[i] = ((const CGFloat *)a)[i] + part * (((const CGFloat *)b)[i] - ((const CGFloat *)a)[i]);
    return r;
}

// Whether two keyframes, at `from` and `to`, are enough for the steps between.
static bool cyl_straight(const CylSamples *s, bool fade, CGSize size, int from, int to)
{
    for (int i = from + 1; i < to; i++) {
        const double part = (double)(i - from) / (to - from);
        if (fade) {
            if (fabs(s->alphas[from] + part * (s->alphas[to] - s->alphas[from]) - s->alphas[i]) > CYL_ALPHA_TOLERANCE) return false;
        } else if (s->alphas[i] > CYL_INVISIBLE) {
            CATransform3D guess = cyl_between(&s->moves[from], &s->moves[to], part);
            if (cyl_apart(&guess, &s->moves[i], size) > s->tolerance) return false;
        }
    }
    return true;
}

// Whether step `to` is where the steps `a` and `b` before or after it lead.
static bool cyl_leads(const CylSamples *s, CGSize size, int a, int b, int to)
{
    if (a < 0 || b < 0 || a > CYL_STEPS || b > CYL_STEPS) return false;
    CATransform3D guess = cyl_between(&s->moves[a], &s->moves[b], 2);
    return cyl_apart(&guess, &s->moves[to], size) < CYL_JUMP / 2;
}

// Whether a script jumps between steps i and i + 1. Fast is not a jump.
static bool cyl_jump(const CylSamples *s, bool fade, CGSize size, int i)
{
    if (fade) return fabsf(s->alphas[i + 1] - s->alphas[i]) > CYL_ALPHA_JUMP;
    // Core Animation can't go from a front to a back other than by turning it.
    if (cyl_faces_away(&s->moves[i]) != cyl_faces_away(&s->moves[i + 1])) return true;
    return cyl_apart(&s->moves[i], &s->moves[i + 1], size) > CYL_JUMP &&
           !cyl_leads(s, size, i - 1, i, i + 1) && !cyl_leads(s, size, i + 2, i + 1, i);
}

static CAKeyframeAnimation *cyl_keyframes(const CylSamples *s, bool fade, CGSize size, NSUInteger *total)
{
    NSMutableArray *values = [NSMutableArray array], *times = [NSMutableArray array];
    void (^key)(int, int) = ^(int value, int time) {
        [values addObject:fade ? @(s->alphas[value]) : [NSValue valueWithCATransform3D:cyl_blendable(s->moves[value])]];
        [times addObject:@((double)time / CYL_STEPS)];
    };
    key(0, 0);
    for (int at = 0; at < CYL_STEPS;) {
        if (cyl_jump(s, fade, size, at)) {
            key(at, at + 1);        // hold, then cut: two keyframes at one time
            key(at + 1, at + 1);
            at++;
            continue;
        }
        // The furthest step a straight stretch reaches, without crossing a jump.
        int limit = at + 1;
        while (limit < CYL_STEPS && !cyl_jump(s, fade, size, limit)) limit++;
        int good = at + 1, reach = 2;
        while (at + reach <= limit && cyl_straight(s, fade, size, at, at + reach)) { good = at + reach; reach *= 2; }
        int bad = MIN(at + reach, limit + 1);
        while (bad - good > 1) {
            const int middle = (good + bad) / 2;
            if (cyl_straight(s, fade, size, at, middle)) good = middle; else bad = middle;
        }
        key(good, good);
        at = good;
    }
    *total += values.count;
    CAKeyframeAnimation *animation = [CAKeyframeAnimation animationWithKeyPath:fade ? @"opacity" : @"transform"];
    animation.values = values;
    animation.keyTimes = times;
    animation.additive = !fade;   // on top of whatever scale SpringBoard gave the layer
    return animation;
}

static CylTrack *cyl_track(const CylSamples *s, CGSize size, NSUInteger *total)
{
    CylTrack *track = [CylTrack new];
    bool moves = false, fades = false;
    const CATransform3D none = CATransform3DIdentity;
    for (int i = 0; i <= CYL_STEPS; i++) {
        moves = moves || cyl_apart(&s->moves[i], &none, size) > 0.02;
        fades = fades || s->alphas[i] < 1 - CYL_INVISIBLE;
    }
    if (moves) track.move = cyl_keyframes(s, false, size, total);
    if (fades) track.fade = cyl_keyframes(s, true, size, total);
#ifdef CYL_CHECK_TRACK
    CYL_CHECK_TRACK(s, size, track);
#endif
    return track;
}

#pragma mark - Recording

static bool cyl_sample(CylSamples *s, int i, CATransform3D move, double alpha)
{
    // Core Animation loses m44 when it blends. Dividing by it draws the same.
    // At 0 or less the layer's middle is behind the viewer: nothing to see.
    if (move.m44 > 0.02) for (int k = 0; k < 16; k++) ((CGFloat *)&move)[k] /= (k == 15 ? 1 : move.m44);
    else { move = CATransform3DIdentity; alpha = 0; }
    move.m44 = 1;
    s->moves[i] = move;
    s->alphas[i] = (float)fmin(1, fmax(0, alpha));
    for (int k = 0; k < 16; k++) if (!isfinite(((CGFloat *)&move)[k])) return false;
    return true;
}

static void cyl_entry(CylEntry *entry, CylStage *stage, CALayer *layer, CGRect frame)
{
    layer.bounds = CGRectMake(0, 0, frame.size.width, frame.size.height);
    layer.position = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    *entry = (CylEntry){ .layer = layer, .home = layer.position, .alpha = 1, .stage = stage };
    entry->view = (CylHandle){ false, entry };
    entry->layerHandle = (CylHandle){ true, entry };
}

// Which row or column something is in, from where its top left corner is.
static long cyl_cell_index(double at, double first, double pitch, long count)
{
    return MIN(MAX(lround((at - first) / pitch), 0), MAX(count, 1) - 1);
}

// Whether a layer's edges stay upright and level, so they need no smoothing.
static bool cyl_is_straight(const CATransform3D *t)
{
    return fabs(t->m12) < 1e-6 && fabs(t->m21) < 1e-6 && fabs(t->m14) < 1e-9 && fabs(t->m24) < 1e-9;
}

CylRecording *cyl_record(NSArray<NSString *> *effects, CylGeometry geometry, NSArray<NSValue *> *icons,
                         BOOL onIcons, NSString **error)
{
    CylRecording *recording = nil;
    NSString *problem = nil;
    @autoreleasepool {
    const NSUInteger count = icons.count;
    const double w = geometry.page.width;
    CylStage stage = { .geometry = geometry, .count = count,
                       .eye = fmax(1, (geometry.screen.width + geometry.screen.height) / 2) };
    stage.icons = calloc(count + 1, sizeof(CylEntry));
    NSMutableArray<CALayer *> *layers = [NSMutableArray array];   // owns them
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [layers addObject:[CALayer layer]];
    cyl_entry(&stage.page, &stage, layers[0], CGRectMake(w, 0, w, geometry.page.height));
    for (NSUInteger i = 0; i < count; i++) {
        const CGRect frame = icons[i].CGRectValue;
        [layers addObject:[CALayer layer]];
        cyl_entry(&stage.icons[i], &stage, layers.lastObject, frame);
        stage.icons[i].column = geometry.cellPitch.width != 0
            ? cyl_cell_index(frame.origin.x, geometry.firstCell.x, geometry.cellPitch.width, geometry.columns)
            : (long)floor(frame.origin.x / (w / MAX(geometry.columns, 1)));
    }
    // Rows: icons come in reading order, so a new one starts where the top drops.
    long row = -1;
    double top = -INFINITY;
    for (NSUInteger i = 0; i < count; i++) {
        if (icons[i].CGRectValue.origin.y > top + 8) { row++; top = icons[i].CGRectValue.origin.y; }
        stage.icons[i].row = geometry.cellPitch.height > 0
            ? cyl_cell_index(top, geometry.firstCell.y, geometry.cellPitch.height, geometry.rows) : row;
    }

    // One block of samples for the page, then one for each icon.
    const size_t steps = CYL_STEPS + 1;
    CATransform3D *moves = calloc(steps * (count + 1), sizeof(CATransform3D));
    float *alphas = calloc(steps * (count + 1), sizeof(float));
    CylSamples *samples = calloc(count + 1, sizeof(CylSamples));
    CylProgram *programs = calloc(effects.count + 1, sizeof(CylProgram));
    lua_State *L = cyl_new_state(&stage);
    bool ok = stage.icons && moves && alphas && samples && programs && L;
    for (NSUInteger i = 0; ok && i <= count; i++) samples[i] = (CylSamples){ moves + i * steps, alphas + i * steps, CYL_TOLERANCE * fmax(1, geometry.looseness) };

    for (NSUInteger p = 0; ok && p < effects.count; p++) {
        programs[p].own = -1;
        for (int i = 0; i < CYL_COUNT; i++) if ([effects[p] isEqualToString:@(kCylEffects[i].name)]) programs[p].own = i;
        if (programs[p].own >= 0) continue;
        ok = cyl_load(L, effects[p]) && lua_pcall(L, 0, 1, 0) == LUA_OK;
        if (ok && !lua_isfunction(L, -1)) { lua_pushstring(L, "the script doesn't return a function"); ok = false; }
        if (ok) programs[p].function = luaL_ref(L, LUA_REGISTRYINDEX);
    }

    // As when swiping on to the next page: each frame runs the page that comes
    // in from the right and the one that leaves to the left.
    bool finite = true;
    if (ok) ok = cyl_step(L, &stage, programs, effects.count, CYL_FIRST_MOVE);
    for (int k = 0; ok && finite && k <= CYL_STEPS / 2; k++) {
        for (int leaves = 0; ok && finite && leaves < 2; leaves++) {
            double offset = 2 * w * k / CYL_STEPS - (leaves ? 0 : w);
            const int at = k + (leaves ? CYL_STEPS / 2 : 0);
            // Exactly 0 is "no swipe yet" to some scripts.
            if (offset == 0) offset = leaves ? 1e-3 : -1e-3;
            ok = cyl_step(L, &stage, programs, effects.count, offset);
            finite = cyl_sample(&samples[0], at, cyl_whole(&stage.page), stage.page.alpha);
            for (NSUInteger i = 0; finite && i < count; i++)
                finite = cyl_sample(&samples[i + 1], at, cyl_whole(&stage.icons[i]), stage.icons[i].alpha);
        }
    }
    [CATransaction commit];

    // A cube is solid: a side that has turned away is hidden by the others. The
    // scripts leave its mirrored back on the screen until the swipe settles.
    for (NSString *effect in effects) {
        if (!ok || !finite || ![effect containsString:@"Cube"]) continue;
        for (NSUInteger k = 0; k < steps * (count + 1); k++) if (cyl_faces_away(&moves[k])) alphas[k] = 0;
        break;
    }

    if (!ok || !finite) {
        problem = !L ? @"out of memory" : !finite ? @"the script gave a position that is not a number"
                                                 : @(lua_tostring(L, -1) ?: "the script failed");
    } else {
        recording = [CylRecording new];
        NSUInteger keyframes = 0;
        // The page's part too: it tilts the icons on it.
        for (NSUInteger k = 0; !recording.tilts && k < steps * (count + 1); k++)
            recording.tilts = alphas[k] > CYL_INVISIBLE && !cyl_is_straight(&moves[k]);
        for (NSUInteger i = 0; i < count; i++) onIcons = onIcons || stage.icons[i].touched;
        if (!onIcons) {
            recording.page = cyl_track(&samples[0], geometry.page, &keyframes);
        } else {
            NSMutableArray<CylTrack *> *tracks = [NSMutableArray array];
            for (NSUInteger i = 0; i < count; i++) {
                CylSamples *s = &samples[i + 1];
                if (stage.page.touched) {
                    const double x = stage.icons[i].home.x - w / 2, y = stage.icons[i].home.y - geometry.page.height / 2;
                    for (int k = 0; k <= CYL_STEPS; k++) {
                        cyl_sample(s, k, cyl_on_page(s->moves[k], samples[0].moves[k], x, y),
                                   s->alphas[k] * samples[0].alphas[k]);
                    }
                }
                [tracks addObject:cyl_track(s, icons[i].CGRectValue.size, &keyframes)];
            }
            recording.icons = tracks;
        }
        recording.keyframes = keyframes;
    }
    if (L) lua_close(L);
    free(programs); free(samples); free(alphas); free(moves); free(stage.icons);
    }
    if (error) *error = problem;
    return recording;
}
