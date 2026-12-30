//
//  cylinder_effects.h
//  Cyanide
//
//  The page-swipe effects of Cylinder, as plain maths: where a page or an icon
//  is for a given swipe position. No UIKit and no SpringBoard, so the tests can
//  check every effect on the Mac.
//
//  d is how far the page is from the middle of the screen, in page widths:
//  0 centred, 1 one page to the right, -1 one page to the left. Every effect
//  is the identity at 0, so the page at rest is always untouched.
//

#ifndef cylinder_effects_h
#define cylinder_effects_h

#include <QuartzCore/QuartzCore.h>
#include <math.h>
#include <stdbool.h>
#include <string.h>

typedef struct {
    const char *name;      // stored in the settings, so don't rename
    bool perIcon;          // false: the page moves as one, one animation for it
    bool fades;
} CylEffect;

enum { CYL_CUBE, CYL_INSIDE, CYL_CYLINDER, CYL_VORTEX, CYL_FLIP, CYL_WAVE, CYL_SPIN, CYL_SCATTER, CYL_DEPTH, CYL_COUNT };

static const CylEffect kCylEffects[CYL_COUNT] = {
    [CYL_CUBE]     = { "Cube",        false, true  },
    [CYL_INSIDE]   = { "Inside Cube", false, false },
    [CYL_CYLINDER] = { "Cylinder",    true,  true  },
    [CYL_VORTEX]   = { "Vortex",      false, true  },
    [CYL_FLIP]     = { "Flip",        false, true  },
    [CYL_WAVE]     = { "Wave",        true,  false },
    [CYL_SPIN]     = { "Spin",        true,  false },
    [CYL_SCATTER]  = { "Scatter",     true,  true  },
    [CYL_DEPTH]    = { "Depth",       false, true  },
};

static inline int cyl_effect_named(const char *name)
{
    for (int i = 0; name && i < CYL_COUNT; i++)
        if (strcmp(kCylEffects[i].name, name) == 0) return i;
    return CYL_CUBE;
}

// `m` moves things in screen space, whose origin is the middle of the screen;
// (sx, sy) is where the layer's own centre is there. Adds the perspective.
static inline CATransform3D cyl_about(CATransform3D m, double sx, double sy, double eye)
{
    CATransform3D persp = CATransform3DIdentity;
    persp.m34 = -1.0 / eye;
    CATransform3D t = CATransform3DConcat(CATransform3DMakeTranslation(sx, sy, 0), m);
    t = CATransform3DConcat(t, persp);
    return CATransform3DConcat(t, CATransform3DMakeTranslation(-sx, -sy, 0));
}

// Opacity of something on a round body of radius r whose front touches the
// screen, turned away by `turn`. Nothing hides the back of a layer, so it fades
// out just before the eye would see it edge-on, which is before a quarter turn.
static inline double cyl_facing(double turn, double r, double eye)
{
    const double away = eye + r - r * cos(turn), across = r * sin(turn);
    const double seen = ((eye + r) * cos(turn) - r) / sqrt(away * away + across * across);
    const double t = fmin(1, fmax(0, (seen - 0.05) / 0.35));
    return t * t * (3 - 2 * t);   // no corners, so few keyframes are enough
}

// The transform and opacity of a page (x = y = 0) or of an icon whose centre
// is (x, y) from the page's, on a page of width w.
static inline CATransform3D cyl_transform(int effect, double d, double x, double y, double w, double *alpha)
{
    const double a = fabs(d), eye = 2.6 * w, sx = x + d * w;
    CATransform3D m = CATransform3DIdentity;
    *alpha = 1;
    if (a < 1e-9) return m;
    switch (effect) {
        case CYL_CUBE:
        case CYL_INSIDE: {
            // A face of a cube of side w, turned about the cube's own middle.
            // Seen from inside, the cube is around the viewer instead.
            const double side = effect == CYL_CUBE ? w / 2 : -w / 2;
            const double turn = effect == CYL_CUBE ? d * M_PI_2 : -d * M_PI_2;
            m = CATransform3DMakeTranslation(-d * w, 0, side);
            m = CATransform3DConcat(m, CATransform3DMakeRotation(turn, 0, 1, 0));
            m = CATransform3DConcat(m, CATransform3DMakeTranslation(0, 0, -side));
            if (effect == CYL_CUBE) *alpha = cyl_facing(turn, side, eye);
            break;
        }
        case CYL_CYLINDER: {
            // Wraps the screen's plane round an upright cylinder. How tightly
            // depends on |d| the same way for both pages, so they stay joined.
            const double bend = sin(M_PI * a) * 1.15 / (w / 2);   // 1 / radius
            if (bend < 1e-9) return m;
            const double r = 1 / bend, turn = sx * bend;
            *alpha = fabs(turn) < M_PI_2 ? cyl_facing(turn, r, eye) : 0;
            m = CATransform3DMakeTranslation(-sx, 0, 0);
            m = CATransform3DConcat(m, CATransform3DMakeRotation(turn, 0, 1, 0));
            m = CATransform3DConcat(m, CATransform3DMakeTranslation(r * sin(turn), 0, r * cos(turn) - r));
            break;
        }
        case CYL_VORTEX: {
            const double s = fmax(1 - a, 0.001);
            m = CATransform3DMakeTranslation(-d * w, 0, 0);
            m = CATransform3DConcat(m, CATransform3DMakeScale(s, s, 1));
            m = CATransform3DConcat(m, CATransform3DMakeRotation(d * M_PI, 0, 0, 1));
            *alpha = 1 - a * a;
            break;
        }
        case CYL_FLIP:
            // Two sides of one card: the far side is hidden past a quarter turn.
            m = CATransform3DMakeTranslation(-d * w, 0, 0);
            m = CATransform3DConcat(m, CATransform3DMakeRotation(d * M_PI, 0, 1, 0));
            *alpha = a < 0.5 ? 1 : 0;
            break;
        case CYL_WAVE:
            m = CATransform3DMakeTranslation(0, sin(M_PI * a) * 46 * sin(sx / w * 2 * M_PI), 0);
            break;
        case CYL_SPIN:
            // About the icon's own middle, so no perspective.
            return CATransform3DMakeRotation(d * 2 * M_PI, 0, 0, 1);
        case CYL_SCATTER: {
            const double out = 1 + 1.6 * a, s = 1 + 0.5 * a;
            m = CATransform3DMakeTranslation(-sx, -y, 0);
            m = CATransform3DConcat(m, CATransform3DMakeScale(s, s, 1));
            m = CATransform3DConcat(m, CATransform3DMakeRotation(d * M_PI_2, 0, 0, 1));
            m = CATransform3DConcat(m, CATransform3DMakeTranslation(x * out + d * w * 0.35, y * out, 0));
            *alpha = fmax(0, 1 - 1.5 * a);
            break;
        }
        case CYL_DEPTH:
            // The page on the left sinks back while the next one slides over it.
            if (d < 0) {
                m = CATransform3DMakeTranslation(a * w, 0, -0.9 * w * a);
                *alpha = 1 - a;
            }
            break;
    }
    return cyl_about(m, sx, y, eye);
}

#endif /* cylinder_effects_h */
