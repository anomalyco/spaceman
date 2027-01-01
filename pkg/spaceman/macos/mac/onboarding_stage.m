/* Miniature macOS desktop stage for the Setup Tour's "Try it" step.
 *
 * Mirrors oracle `agent/src/onboarding/stage.rs` and `stage/{menu_bar,hud,window}.rs`:
 * a 464x290 display (6pt bezel r16, 452x278 r10 dark desktop), deep night-blue wallpaper
 * with four eased drifting radial glows, two workspaces of two crisp miniature windows
 * ([Safari, Terminal] and [Notes, Mail]), a 14pt menu bar, and the miniature Workspace
 * HUD capsule at the bottom with its active marker and stacked Fullscreen peek.
 */
#include "onboarding_shared.h"
#include "spaceman_mac_test.h"

#include <math.h>
#include <string.h>

#define SM_ST_MENU_H      14.0
#define SM_ST_EDGE        8.0
#define SM_ST_GAP         8.0
#define SM_ST_PEEK        5.0
#define SM_ST_PEEK_INSET  12.0
#define SM_ST_WIN_RADIUS  8.0
#define SM_ST_TOOLBAR_H   22.0
#define SM_ST_LIGHT       5.0
#define SM_ST_DRIFT_BY    16.0
#define SM_ST_AWAY_SCALE  0.94
#define SM_ST_AWAY_ALPHA  0.35

typedef struct SmUnitFrame {
    CGFloat x;
    CGFloat y;
    CGFloat w;
    CGFloat h;
    uint8_t pose; /* 0 = Tiled, 1 = Lifted, 2 = Behind */
} SmUnitFrame;

static NSString *sm_stage_bundle(NSUInteger ws, NSUInteger slot) {
    if (ws == 0) {
        return slot == 0 ? @"com.apple.Safari" : @"com.apple.Terminal";
    }
    return slot == 0 ? @"com.apple.Notes" : @"com.apple.mail";
}

static NSString *sm_stage_app_title(NSUInteger ws, NSUInteger slot) {
    if (ws == 0) {
        return slot == 0 ? @"Safari" : @"Terminal";
    }
    return slot == 0 ? @"Notes" : @"Mail";
}

static void sm_stage_unit_frames(SmOnboardingDemoDesk desk, SmUnitFrame out[2]) {
    const SmUnitFrame whole = { 0.0, 0.0, 1.0, 1.0, 0u };
    if (desk.mode == SM_ONBOARDING_DEMO_TILED) {
        out[0] = (SmUnitFrame){ 0.0, 0.0, 0.5, 1.0, 0u };
        out[1] = (SmUnitFrame){ 0.5, 0.0, 0.5, 1.0, 0u };
        return;
    }
    SmUnitFrame focused = whole;
    SmUnitFrame other = whole;
    if (desk.mode == SM_ONBOARDING_DEMO_FLOATED) {
        focused = (SmUnitFrame){ 0.2, 0.13, 0.6, 0.7, 1u };
        other = whole;
    } else {
        focused = whole;
        other = (SmUnitFrame){ 0.0, 0.0, 1.0, 1.0, 2u };
    }
    if (desk.focus == 0) {
        out[0] = focused;
        out[1] = other;
    } else {
        out[0] = other;
        out[1] = focused;
    }
}

static NSRect sm_stage_screen_rect(SmUnitFrame f, uint8_t mode) {
    CGFloat deskW = SM_OB_SCREEN_W - 2.0 * SM_ST_EDGE + SM_ST_GAP;
    CGFloat deskH = SM_OB_SCREEN_H - SM_ST_MENU_H - 2.0 * SM_ST_EDGE + SM_ST_GAP;
    CGFloat x = SM_ST_EDGE + f.x * deskW;
    CGFloat y = SM_ST_MENU_H + SM_ST_EDGE + f.y * deskH;
    CGFloat w = f.w * deskW - SM_ST_GAP;
    CGFloat h = f.h * deskH - SM_ST_GAP;
    if (f.pose == 2u) {
        return NSMakeRect(x + SM_ST_PEEK_INSET, y, w - 2.0 * SM_ST_PEEK_INSET, SM_ST_PEEK + SM_ST_WIN_RADIUS);
    }
    if (f.pose == 0u && mode == SM_ONBOARDING_DEMO_FULLSCREEN) {
        return NSMakeRect(x, y + SM_ST_PEEK, w, h - SM_ST_PEEK);
    }
    return NSMakeRect(x, y, w, h);
}

void sm_onboarding_stage_target(
    uint8_t workspace, const SmOnboardingDemoDesk desks[2], BOOL reduce_motion,
    SmOnboardingStagePose *out
) {
    if (out == NULL) {
        return;
    }
    uint8_t ws = workspace > 0u ? 1u : 0u;
    out->workspace = ws;
    out->workspace_pos = (CGFloat)ws;
    out->reduce_motion = reduce_motion;
    for (NSUInteger i = 0; i < 2; i++) {
        out->desks[i] = desks[i];
        SmUnitFrame uf[2];
        sm_stage_unit_frames(desks[i], uf);
        for (NSUInteger s = 0; s < 2; s++) {
            out->rects[i][s] = sm_stage_screen_rect(uf[s], desks[i].mode);
            out->lift[i][s] = uf[s].pose == 1u ? 1.0 : 0.0;
            out->behind[i][s] = uf[s].pose == 2u ? 1.0 : 0.0;
        }
    }
}

/* ------------------------------------------------------------------------- */
/* Wallpaper                                                                 */
/* ------------------------------------------------------------------------- */

static void sm_stage_radial_glow(
    CGContextRef ctx, CGFloat cx, CGFloat cy, CGFloat rx, CGFloat ry, SmDrawColor color, CGFloat strength
) {
    if (!(rx > 0.5) || !(ry > 0.5) || !(strength > 0.001)) {
        return;
    }
    const CGFloat locs[5] = { 0.0, 0.30, 0.60, 0.82, 1.0 };
    const CGFloat comps[20] = {
        color.r, color.g, color.b, strength,
        color.r, color.g, color.b, strength * 0.70,
        color.r, color.g, color.b, strength * 0.26,
        color.r, color.g, color.b, strength * 0.07,
        color.r, color.g, color.b, 0.0,
    };
    CGGradientRef g = CGGradientCreateWithColorComponents(sm_draw_srgb(), comps, locs, 5);
    if (g == NULL) {
        return;
    }
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, cx, cy);
    CGContextScaleCTM(ctx, rx, ry);
    CGContextDrawRadialGradient(ctx, g, CGPointZero, 0.0, CGPointZero, 1.0, 0);
    CGContextRestoreGState(ctx);
    CGGradientRelease(g);
}

static void sm_stage_draw_wallpaper(CGContextRef ctx, CGFloat ws_pos, BOOL reduce_motion) {
    sm_settings_vertical_gradient(
        ctx, sm_draw_rgb(0x0F1733, 1.0), sm_draw_rgb(0x080716, 1.0), 0.0, SM_OB_SCREEN_H
    );
    CGFloat w = SM_OB_SCREEN_W + 2.0 * SM_ST_DRIFT_BY;
    CGFloat h = SM_OB_SCREEN_H;
    CGFloat ox = -SM_ST_DRIFT_BY * 0.5 - (reduce_motion ? 0.0 : ws_pos * SM_ST_DRIFT_BY);
    /* Broad sapphire band, lower-left violet, lower-right ember, upper-right cool haze. */
    sm_stage_radial_glow(ctx, ox + w * 0.36, h * 0.58, 380.0, 110.0, sm_draw_rgb(0x2D64D8, 1.0), 0.58);
    sm_stage_radial_glow(ctx, ox + w * 0.06, h * 0.95, 240.0, 140.0, sm_draw_rgb(0x7B3FD1, 1.0), 0.48);
    sm_stage_radial_glow(ctx, ox + w * 0.95, h * 1.02, 230.0, 110.0, sm_draw_rgb(0xD97236, 1.0), 0.34);
    sm_stage_radial_glow(ctx, ox + w * 0.82, h * 0.10, 210.0, 120.0, sm_draw_rgb(0x4E92C4, 1.0), 0.22);
}

/* ------------------------------------------------------------------------- */
/* Shared mini-window chrome                                                 */
/* ------------------------------------------------------------------------- */

static NSFont *sm_stage_mono(CGFloat size, NSFontWeight weight) {
    return [NSFont monospacedSystemFontOfSize:size weight:weight];
}

static void sm_stage_draw_lights(CGContextRef ctx, CGFloat x, CGFloat cy, BOOL focused) {
    const SmDrawColor lit[3] = {
        sm_draw_rgb(0xFF5F57, 1.0),
        sm_draw_rgb(0xFEBC2E, 1.0),
        sm_draw_rgb(0x28C840, 1.0),
    };
    const SmDrawColor dim = sm_draw_rgb(0x45454B, 1.0);
    for (int i = 0; i < 3; i++) {
        CGFloat lx = x + (CGFloat)i * (SM_ST_LIGHT + 3.2);
        NSRect r = NSMakeRect(lx, cy - SM_ST_LIGHT / 2.0, SM_ST_LIGHT, SM_ST_LIGHT);
        sm_settings_dot(ctx, NSMidX(r), cy, SM_ST_LIGHT, focused ? lit[i] : dim);
        sm_settings_stroke_inside(ctx, r, SM_ST_LIGHT / 2.0, 0.4, sm_draw_black(0.24));
    }
}

static void sm_stage_draw_chevron(CGContextRef ctx, CGFloat cx, CGFloat cy, BOOL right, SmDrawColor c) {
    CGFloat dir = right ? 1.0 : -1.0;
    CGContextSaveGState(ctx);
    sm_draw_set_stroke(ctx, c);
    CGContextSetLineWidth(ctx, 0.9);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextMoveToPoint(ctx, cx - dir * 1.2, cy - 2.3);
    CGContextAddLineToPoint(ctx, cx + dir * 1.2, cy);
    CGContextAddLineToPoint(ctx, cx - dir * 1.2, cy + 2.3);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

static SmDrawColor sm_stage_surface(NSUInteger ws, NSUInteger slot) {
    if (ws == 0 && slot == 0) {
        return sm_draw_rgb(0x121110, 1.0); /* Safari warm near-black */
    }
    if (ws == 0 && slot == 1) {
        return sm_draw_rgb(0x141519, 0.94); /* Terminal translucent charcoal */
    }
    if (ws == 1 && slot == 0) {
        return sm_draw_rgb(0x1C1B19, 1.0); /* Notes warm graphite */
    }
    return sm_draw_rgb(0x1B1C20, 1.0); /* Mail cool graphite */
}

/* ------------------------------------------------------------------------- */
/* 4 miniature app drawers                                                   */
/* ------------------------------------------------------------------------- */

static void sm_stage_draw_safari(CGContextRef ctx, NSRect r, BOOL focused, BOOL lifted) {
    CGFloat x = r.origin.x;
    CGFloat y = r.origin.y;
    CGFloat w = r.size.width;
    CGFloat h = r.size.height;
    SmDrawColor tool = focused ? sm_draw_white(0.72) : sm_draw_white(0.36);
    SmDrawColor amber = sm_draw_rgb(0xF2A63A, 1.0);

    /* Toolbar */
    sm_draw_set_fill(ctx, sm_draw_rgb(0x262629, 1.0));
    CGContextFillRect(ctx, CGRectMake(x, y, w, SM_ST_TOOLBAR_H));
    CGFloat tcy = y + SM_ST_TOOLBAR_H / 2.0;
    sm_stage_draw_lights(ctx, x + 8.0, tcy, focused);
    sm_stage_draw_chevron(ctx, x + 38.0, tcy, NO, tool);
    sm_stage_draw_chevron(ctx, x + 46.0, tcy, YES, sm_settings_alpha(tool, 0.45));

    /* Keep clear breathing room after the forward chevron (right edge ~x+47.7) and before `+`. */
    CGFloat addrLeft = x + 58.0;
    CGFloat addrRight = x + w - 22.0;
    CGFloat addrAvail = fmax(addrRight - addrLeft, 40.0);
    CGFloat addrW = fmin(130.0, fmin(addrAvail, fmax(w - 98.0, 40.0)));
    CGFloat addrX = fmax(addrLeft, x + (w - addrW) / 2.0);
    if (addrX + addrW > addrRight) {
        addrX = fmax(addrLeft, addrRight - addrW);
    }
    NSRect addr = NSMakeRect(addrX, tcy - 6.25, addrW, 12.5);
    sm_settings_fill_round(ctx, addr, 4.0, sm_draw_white(0.08));
    sm_settings_text(@"anoma.ly/hex", sm_settings_font(4.8, NSFontWeightMedium),
        sm_draw_white(focused ? 0.88 : 0.55), addr, SmSettingsAlignCenter);
    sm_settings_symbol(ctx, @"lock.fill", NSMakeRect(addr.origin.x + 5.0, tcy - 2.6, 5.2, 5.2),
        4.2, NSFontWeightMedium, sm_draw_white(0.45));
    sm_settings_symbol(ctx, @"arrow.clockwise", NSMakeRect(NSMaxX(addr) - 10.0, tcy - 2.6, 5.2, 5.2),
        4.2, NSFontWeightMedium, sm_draw_white(0.45));
    sm_settings_symbol(ctx, @"plus", NSMakeRect(x + w - 14.0, tcy - 3.0, 6.0, 6.0),
        5.0, NSFontWeightMedium, tool);

    /* Tab strip */
    CGFloat tabY = y + SM_ST_TOOLBAR_H;
    CGFloat tabH = 12.0;
    sm_draw_set_fill(ctx, sm_draw_rgb(0x1B1B1E, 1.0));
    CGContextFillRect(ctx, CGRectMake(x, tabY, w, tabH));
    NSArray<NSString *> *tabs = @[ @"Hex - Voice for Mac", @"Spaceman Docs", @"Release Notes" ];
    CGFloat tw = (w - 8.0) / 3.0;
    for (NSUInteger i = 0; i < 3; i++) {
        NSRect tr = NSMakeRect(x + 4.0 + (CGFloat)i * tw, tabY + 1.5, tw - 2.0, tabH - 3.0);
        if (i == 0) {
            sm_settings_fill_round(ctx, tr, 3.0, sm_draw_rgb(0x2C2C30, 1.0));
        }
        sm_settings_text(tabs[i], sm_settings_font(4.1, i == 0 ? NSFontWeightMedium : NSFontWeightRegular),
            sm_draw_white(i == 0 ? 0.85 : 0.42), NSInsetRect(tr, 4.0, 0.0), SmSettingsAlignCenter);
    }
    sm_settings_hairline(ctx, x, tabY + tabH, w, sm_draw_black(0.55));

    /* Page: warm amber halo + minimal product hero */
    CGFloat py = tabY + tabH;
    CGFloat ph = h - (py - y);
    if (ph <= 20.0) {
        return;
    }
    sm_stage_radial_glow(ctx, x + w * 0.5, py + ph * 0.34, w * 0.55, ph * 0.38, amber, 0.14);

    /* Page nav */
    CGFloat navY = py + 11.0;
    sm_settings_dot(ctx, x + 16.0, navY, 4.0, amber);
    sm_settings_text_line(@"Hex", sm_settings_font(6.0, NSFontWeightBold), sm_draw_white(0.92),
        x + 21.0, navY, 40.0, SmSettingsAlignLeft);
    sm_settings_text_line(@"Features   Privacy   Download", sm_settings_font(4.4, NSFontWeightMedium),
        sm_draw_white(0.52), x + w - 104.0, navY, 90.0, SmSettingsAlignRight);

    /* Hero headline */
    CGFloat hy = py + (lifted ? 32.0 : 42.0);
    NSRect pill = NSMakeRect(x + (w - 58.0) / 2.0, hy - 12.0, 58.0, 9.5);
    sm_settings_round(ctx, pill, 4.75, sm_settings_alpha(amber, 0.14), sm_settings_alpha(amber, 0.35));
    sm_settings_text(@"Local on Apple silicon", sm_settings_font(3.8, NSFontWeightSemibold),
        amber, pill, SmSettingsAlignCenter);

    sm_settings_text_line(@"Speak, and it", sm_settings_font(14.5, NSFontWeightBold), sm_draw_white(0.95),
        x + 12.0, hy + 11.0, w - 24.0, SmSettingsAlignCenter);
    sm_settings_text_line(@"lands right there.", sm_settings_font(14.5, NSFontWeightBold), sm_draw_white(0.95),
        x + 12.0, hy + 26.5, w - 24.0, SmSettingsAlignCenter);
    sm_settings_text_line(@"Fast, private dictation that stays on your Mac.",
        sm_settings_font(5.2, NSFontWeightRegular), sm_draw_white(0.58),
        x + 16.0, hy + 42.0, w - 32.0, SmSettingsAlignCenter);

    NSRect cta = NSMakeRect(x + (w - 56.0) / 2.0, hy + 53.0, 56.0, 13.0);
    sm_settings_fill_round(ctx, cta, 6.5, amber);
    sm_settings_text(@"Download for Mac", sm_settings_font(4.5, NSFontWeightSemibold),
        sm_draw_rgb(0x18120A, 1.0), cta, SmSettingsAlignCenter);

    /* Feature row when there is vertical room */
    CGFloat fy = hy + 82.0;
    if (!lifted && fy + 42.0 < y + h) {
        CGFloat pad = 14.0;
        CGFloat gap = 6.0;
        CGFloat cw = (w - pad * 2.0 - gap * 2.0) / 3.0;
        NSArray<NSString *> *titles = @[ @"Instant", @"On-device", @"Every app" ];
        NSArray<NSString *> *subs = @[ @"Hold, talk, release.", @"Stays on your Mac.", @"Pastes anywhere." ];
        for (NSUInteger i = 0; i < 3; i++) {
            NSRect card = NSMakeRect(x + pad + (CGFloat)i * (cw + gap), fy, cw, 38.0);
            sm_settings_round(ctx, card, 5.0, sm_draw_white(0.045), sm_draw_white(0.08));
            sm_settings_dot(ctx, card.origin.x + 8.0, card.origin.y + 9.5, 3.2, sm_settings_alpha(amber, 0.85));
            sm_settings_text_line(titles[i], sm_settings_font(4.9, NSFontWeightSemibold), sm_draw_white(0.88),
                card.origin.x + 6.5, card.origin.y + 19.0, cw - 13.0, SmSettingsAlignLeft);
            sm_settings_text_line(subs[i], sm_settings_font(3.8, NSFontWeightRegular), sm_draw_white(0.46),
                card.origin.x + 6.5, card.origin.y + 27.5, cw - 13.0, SmSettingsAlignLeft);
        }
    }
}

typedef struct SmTermRun {
    const char *text;
    uint32_t hex;
    CGFloat alpha;
    BOOL bold;
} SmTermRun;

static void sm_stage_draw_term_line(
    CGContextRef ctx, CGFloat x, CGFloat cy, CGFloat max_x, const SmTermRun *runs, size_t count
) {
    SM_SETTINGS_UNUSED(ctx);
    CGFloat cx = x;
    for (size_t i = 0; i < count; i++) {
        if (cx >= max_x) {
            break;
        }
        NSString *s = [NSString stringWithUTF8String:runs[i].text];
        if (s.length == 0) {
            continue;
        }
        NSFont *font = sm_stage_mono(4.9, runs[i].bold ? NSFontWeightBold : NSFontWeightRegular);
        CGFloat w = sm_draw_text_width(s, font);
        sm_settings_text_line(s, font, sm_draw_rgb(runs[i].hex, runs[i].alpha), cx, cy, max_x - cx, SmSettingsAlignLeft);
        cx += w;
    }
}

static void sm_stage_draw_terminal(CGContextRef ctx, NSRect r, BOOL focused) {
    CGFloat x = r.origin.x;
    CGFloat y = r.origin.y;
    CGFloat w = r.size.width;
    CGFloat tcy = y + SM_ST_TOOLBAR_H / 2.0;
    sm_stage_draw_lights(ctx, x + 8.0, tcy, focused);
    sm_settings_text_line(@"spaceman - zsh", sm_settings_font(4.8, NSFontWeightMedium),
        sm_draw_white(focused ? 0.62 : 0.36), x + 36.0, tcy, w - 72.0, SmSettingsAlignCenter);

    CGFloat lx = x + 10.0;
    CGFloat maxX = x + w - 10.0;
    CGFloat cy = y + SM_ST_TOOLBAR_H + 8.0;
    const CGFloat lh = 8.0;

    const SmTermRun prompt[3] = {
        { "~/code/spaceman", 0x6EC8E8, 1.0, YES },
        { " on ", 0xFFFFFF, 0.38, NO },
        { "dev", 0xB98EF0, 1.0, YES },
    };
    const SmTermRun cmd1[2] = {
        { "> ", 0x5AD68A, 1.0, YES },
        { "scripts/check --no-web", 0xFFFFFF, 0.94, NO },
    };
    const SmTermRun out1[2] = {
        { "  ok  ", 0x5AD68A, 1.0, YES },
        { "format, lint, and canon (0 findings)", 0xFFFFFF, 0.76, NO },
    };
    const SmTermRun out2[2] = {
        { "  ok  ", 0x5AD68A, 1.0, YES },
        { "workspace tests passed in 1.42s", 0xFFFFFF, 0.76, NO },
    };
    const SmTermRun cmd2[3] = {
        { "> ", 0x5AD68A, 1.0, YES },
        { "spaceman ", 0xFFFFFF, 0.94, NO },
        { "doctor", 0xF0C05A, 1.0, NO },
    };
    const SmTermRun doc1[2] = {
        { "  tiling      ", 0xFFFFFF, 0.42, NO },
        { "active (2 workspaces)", 0xFFFFFF, 0.82, NO },
    };
    const SmTermRun doc2[2] = {
        { "  restores    ", 0xFFFFFF, 0.42, NO },
        { "14 clean, 0 failed", 0x5AD68A, 0.92, NO },
    };
    const SmTermRun doc3[2] = {
        { "  anomalies   ", 0xFFFFFF, 0.42, NO },
        { "none in the last 24h", 0xFFFFFF, 0.76, NO },
    };
    const SmTermRun cmd3[2] = {
        { "> ", 0x5AD68A, 1.0, YES },
        { "git status -sb", 0xFFFFFF, 0.94, NO },
    };
    const SmTermRun gs1[2] = {
        { "## ", 0xFFFFFF, 0.38, NO },
        { "dev...origin/dev", 0x6EC8E8, 0.9, NO },
    };
    const SmTermRun idle[1] = {
        { "> ", 0x5AD68A, 1.0, YES },
    };

    sm_stage_draw_term_line(ctx, lx, cy, maxX, prompt, 3); cy += lh;
    sm_stage_draw_term_line(ctx, lx, cy, maxX, cmd1, 2);   cy += lh;
    sm_stage_draw_term_line(ctx, lx, cy, maxX, out1, 2);   cy += lh;
    sm_stage_draw_term_line(ctx, lx, cy, maxX, out2, 2);   cy += lh * 1.6;
    sm_stage_draw_term_line(ctx, lx, cy, maxX, prompt, 3); cy += lh;
    sm_stage_draw_term_line(ctx, lx, cy, maxX, cmd2, 3);   cy += lh;
    sm_stage_draw_term_line(ctx, lx, cy, maxX, doc1, 2);   cy += lh;
    sm_stage_draw_term_line(ctx, lx, cy, maxX, doc2, 2);   cy += lh;
    sm_stage_draw_term_line(ctx, lx, cy, maxX, doc3, 2);   cy += lh * 1.6;
    sm_stage_draw_term_line(ctx, lx, cy, maxX, prompt, 3); cy += lh;
    sm_stage_draw_term_line(ctx, lx, cy, maxX, cmd3, 2);   cy += lh;
    sm_stage_draw_term_line(ctx, lx, cy, maxX, gs1, 2);    cy += lh * 1.6;
    sm_stage_draw_term_line(ctx, lx, cy, maxX, prompt, 3); cy += lh;
    sm_stage_draw_term_line(ctx, lx, cy, maxX, idle, 1);

    /* Subtle block cursor */
    if (cy < NSMaxY(r) - 6.0) {
        NSRect cur = NSMakeRect(lx + 7.5, cy - 3.0, 3.2, 6.0);
        if (focused) {
            sm_settings_fill_round(ctx, cur, 0.7, sm_draw_white(0.78));
        } else {
            sm_settings_stroke_inside(ctx, cur, 0.7, 0.5, sm_draw_white(0.4));
        }
    }
}

static void sm_stage_draw_notes(CGContextRef ctx, NSRect r, BOOL focused) {
    CGFloat x = r.origin.x;
    CGFloat y = r.origin.y;
    CGFloat w = r.size.width;
    CGFloat h = r.size.height;
    CGFloat sideW = fmin(64.0, w * 0.34);
    SmDrawColor amber = sm_draw_rgb(0xF0C040, 1.0);

    /* Sidebar */
    sm_draw_set_fill(ctx, sm_draw_rgb(0x252421, 1.0));
    CGContextFillRect(ctx, CGRectMake(x, y, sideW, h));
    sm_settings_vline(ctx, x + sideW, y, h, sm_draw_black(0.45));
    sm_stage_draw_lights(ctx, x + 8.0, y + SM_ST_TOOLBAR_H / 2.0, focused);

    sm_settings_text_line(@"iCloud", sm_settings_font(4.0, NSFontWeightSemibold), sm_draw_white(0.38),
        x + 8.0, y + 27.0, sideW - 12.0, SmSettingsAlignLeft);

    NSArray<NSString *> *folders = @[ @"All iCloud", @"Notes", @"Projects", @"Reading" ];
    NSArray<NSString *> *counts = @[ @"28", @"14", @"9", @"5" ];
    for (NSUInteger i = 0; i < folders.count; i++) {
        NSRect fr = NSMakeRect(x + 4.0, y + 33.0 + (CGFloat)i * 12.0, sideW - 8.0, 10.5);
        if (i == 1) {
            sm_settings_fill_round(ctx, fr, 3.5, sm_draw_white(0.10));
        }
        sm_settings_symbol(ctx, @"folder", NSMakeRect(fr.origin.x + 3.5, NSMidY(fr) - 2.6, 5.5, 5.2),
            4.5, NSFontWeightMedium, amber);
        sm_settings_text_line(folders[i], sm_settings_font(4.6, NSFontWeightRegular), sm_draw_white(0.86),
            fr.origin.x + 11.5, NSMidY(fr), fr.size.width - 21.0, SmSettingsAlignLeft);
        sm_settings_text_line(counts[i], sm_settings_tabular_font(4.4, NSFontWeightRegular), sm_draw_white(0.38),
            NSMaxX(fr) - 11.0, NSMidY(fr), 8.5, SmSettingsAlignRight);
    }

    /* Note pane */
    CGFloat nx = x + sideW + 12.0;
    CGFloat nw = w - sideW - 22.0;
    if (nw <= 20.0) {
        return;
    }
    SmDrawColor tool = focused ? sm_draw_white(0.68) : sm_draw_white(0.34);
    sm_settings_symbol(ctx, @"checklist", NSMakeRect(x + w - 28.0, y + 7.5, 7.0, 7.0), 5.5, NSFontWeightRegular, tool);
    sm_settings_symbol(ctx, @"square.and.pencil", NSMakeRect(x + w - 16.0, y + 7.5, 7.0, 7.0), 5.5, NSFontWeightRegular, tool);

    sm_settings_text_line(@"Today at 2:04 PM", sm_settings_font(4.2, NSFontWeightRegular), sm_draw_white(0.36),
        nx, y + 29.0, nw, SmSettingsAlignCenter);
    sm_settings_text_line(@"Afternoon checklist", sm_settings_font(9.2, NSFontWeightBold), sm_draw_white(0.94),
        nx, y + 43.0, nw, SmSettingsAlignLeft);

    NSArray<NSString *> *items = @[
        @"Group browser and terminal on 1",
        @"Keep notes and inbox on 2",
        @"Try floating a quick window",
        @"Fill the screen for deep focus",
        @"Send release notes to the team",
    ];
    const BOOL done[5] = { YES, YES, NO, NO, NO };
    for (NSUInteger i = 0; i < items.count; i++) {
        CGFloat iy = y + 59.0 + (CGFloat)i * 12.5;
        if (iy > y + h - 8.0) {
            break;
        }
        NSRect box = NSMakeRect(nx, iy - 2.8, 5.6, 5.6);
        if (done[i]) {
            sm_settings_fill_round(ctx, box, 2.8, amber);
            CGContextSaveGState(ctx);
            sm_draw_set_stroke(ctx, sm_draw_rgb(0x1C1B19, 1.0));
            CGContextSetLineWidth(ctx, 0.75);
            CGContextSetLineCap(ctx, kCGLineCapRound);
            CGContextSetLineJoin(ctx, kCGLineJoinRound);
            CGContextMoveToPoint(ctx, box.origin.x + 1.5, box.origin.y + 2.9);
            CGContextAddLineToPoint(ctx, box.origin.x + 2.4, box.origin.y + 3.8);
            CGContextAddLineToPoint(ctx, box.origin.x + 4.1, box.origin.y + 1.8);
            CGContextStrokePath(ctx);
            CGContextRestoreGState(ctx);
        } else {
            sm_settings_stroke_inside(ctx, box, 2.8, 0.65, sm_draw_white(0.34));
        }
        sm_settings_text_line(items[i], sm_settings_font(5.3, NSFontWeightRegular),
            sm_draw_white(done[i] ? 0.48 : 0.86), nx + 9.5, iy, nw - 9.5, SmSettingsAlignLeft);
    }
}

static void sm_stage_draw_mail(CGContextRef ctx, NSRect r, BOOL focused) {
    CGFloat x = r.origin.x;
    CGFloat y = r.origin.y;
    CGFloat w = r.size.width;
    CGFloat h = r.size.height;
    CGFloat listW = fmin(92.0, w * 0.42);
    SmDrawColor blue = sm_draw_rgb(0x2B6FE8, 1.0);
    SmDrawColor tool = focused ? sm_draw_white(0.68) : sm_draw_white(0.34);

    /* Toolbar */
    sm_draw_set_fill(ctx, sm_draw_rgb(0x242529, 1.0));
    CGContextFillRect(ctx, CGRectMake(x, y, w, SM_ST_TOOLBAR_H));
    sm_settings_hairline(ctx, x, y + SM_ST_TOOLBAR_H, w, sm_draw_black(0.5));
    CGFloat tcy = y + SM_ST_TOOLBAR_H / 2.0;
    sm_stage_draw_lights(ctx, x + 8.0, tcy, focused);
    sm_settings_text_line(@"Inbox", sm_settings_font(5.6, NSFontWeightBold), sm_draw_white(0.90),
        x + 36.0, tcy, listW - 38.0, SmSettingsAlignLeft);
    sm_settings_symbol(ctx, @"arrowshape.turn.up.left", NSMakeRect(x + w - 28.0, tcy - 3.5, 7.0, 7.0),
        5.2, NSFontWeightRegular, tool);
    sm_settings_symbol(ctx, @"square.and.pencil", NSMakeRect(x + w - 16.0, tcy - 3.5, 7.0, 7.0),
        5.2, NSFontWeightRegular, tool);

    /* Message list */
    CGFloat by = y + SM_ST_TOOLBAR_H;
    CGFloat bh = h - SM_ST_TOOLBAR_H;
    sm_draw_set_fill(ctx, sm_draw_rgb(0x202125, 1.0));
    CGContextFillRect(ctx, CGRectMake(x, by, listW, bh));
    sm_settings_vline(ctx, x + listW, by, bh, sm_draw_black(0.45));

    NSArray<NSString *> *senders = @[ @"Design Team", @"GitHub", @"Calendar", @"Releases" ];
    NSArray<NSString *> *times = @[ @"2:09 PM", @"1:48 PM", @"12:30 PM", @"Yesterday" ];
    NSArray<NSString *> *subjects = @[ @"New workspace HUD", @"CI passed on dev", @"Sync at 3:00 PM", @"Spaceman 0.3.11" ];
    NSArray<NSString *> *previews = @[ @"The layout pills feel crisp...", @"All checks finished green.", @"Room 4B or call link.", @"Signed and notarized build." ];
    for (NSUInteger i = 0; i < senders.count; i++) {
        NSRect mr = NSMakeRect(x + 4.0, by + 5.0 + (CGFloat)i * 27.0, listW - 8.0, 24.0);
        if (mr.origin.y > y + h) {
            break;
        }
        BOOL picked = i == 0;
        if (picked) {
            sm_settings_fill_round(ctx, mr, 4.0, sm_settings_alpha(blue, focused ? 0.95 : 0.52));
        } else if (i > 1) {
            sm_settings_hairline(ctx, mr.origin.x + 8.0, mr.origin.y - 1.5, mr.size.width - 10.0, sm_draw_white(0.06));
        }
        if (i == 1) {
            sm_settings_dot(ctx, mr.origin.x + 4.5, mr.origin.y + 6.5, 3.2, blue);
        }
        CGFloat tx = mr.origin.x + 8.5;
        CGFloat tw = mr.size.width - 12.0;
        sm_settings_text_line(senders[i], sm_settings_font(4.8, NSFontWeightBold),
            sm_draw_white(picked ? 0.98 : 0.90), tx, mr.origin.y + 6.5, tw - 22.0, SmSettingsAlignLeft);
        sm_settings_text_line(times[i], sm_settings_font(3.8, NSFontWeightRegular),
            sm_draw_white(picked ? 0.75 : 0.38), NSMaxX(mr) - 24.0, mr.origin.y + 6.5, 21.0, SmSettingsAlignRight);
        sm_settings_text_line(subjects[i], sm_settings_font(4.3, NSFontWeightMedium),
            sm_draw_white(picked ? 0.92 : 0.74), tx, mr.origin.y + 12.8, tw, SmSettingsAlignLeft);
        sm_settings_text_line(previews[i], sm_settings_font(4.0, NSFontWeightRegular),
            sm_draw_white(picked ? 0.72 : 0.42), tx, mr.origin.y + 18.5, tw, SmSettingsAlignLeft);
    }

    /* Reading pane */
    CGFloat rx = x + listW + 10.0;
    CGFloat rw = w - listW - 18.0;
    if (rw <= 24.0) {
        return;
    }
    NSRect avatar = NSMakeRect(rx, by + 10.0, 13.0, 13.0);
    sm_settings_fill_round(ctx, avatar, 6.5, sm_draw_rgb(0x3A5078, 1.0));
    sm_settings_text(@"DT", sm_settings_font(5.0, NSFontWeightSemibold), sm_draw_white(0.92), avatar, SmSettingsAlignCenter);
    sm_settings_text_line(@"Design Team", sm_settings_font(5.2, NSFontWeightBold), sm_draw_white(0.92),
        rx + 17.0, by + 13.8, rw - 17.0, SmSettingsAlignLeft);
    sm_settings_text_line(@"New workspace HUD", sm_settings_font(4.6, NSFontWeightMedium), sm_draw_white(0.66),
        rx + 17.0, by + 20.2, rw - 17.0, SmSettingsAlignLeft);
    sm_settings_hairline(ctx, rx, by + 29.0, rw, sm_draw_white(0.08));

    NSArray<NSString *> *body = @[
        @"Hey,",
        @"",
        @"The layout pills feel crisp on both",
        @"displays. Switching workspaces stays",
        @"instant, and the fullscreen stack",
        @"reads cleanly at a glance.",
        @"",
        @"Ready to ship whenever you are.",
    ];
    for (NSUInteger i = 0; i < body.count; i++) {
        CGFloat ly = by + 39.0 + (CGFloat)i * 7.8;
        if (ly > y + h - 6.0) {
            break;
        }
        if (body[i].length > 0) {
            sm_settings_text_line(body[i], sm_settings_font(4.9, NSFontWeightRegular), sm_draw_white(0.78),
                rx, ly, rw, SmSettingsAlignLeft);
        }
    }
}

/* ------------------------------------------------------------------------- */
/* Window, menu bar, and miniature HUD                                       */
/* ------------------------------------------------------------------------- */

static void sm_stage_draw_window(
    CGContextRef ctx, NSUInteger ws, NSUInteger slot, NSRect r, uint8_t mode,
    BOOL focused, CGFloat lift, CGFloat behind, CGFloat shadow_scale
) {
    if (!(r.size.width > 2.0) || !(r.size.height > 2.0)) {
        return;
    }
    CGFloat px = sm_settings_pixel(ctx);
    SmDrawColor surface = sm_stage_surface(ws, slot);

    /* Layered resting vs lifted shadows. */
    sm_settings_shadow(ctx, r, SM_ST_WIN_RADIUS, 1.0, 2.0, sm_draw_black(0.42), shadow_scale);
    if (lift < 0.99) {
        CGFloat rest = 1.0 - lift;
        sm_settings_shadow(ctx, r, SM_ST_WIN_RADIUS, 4.0, 12.0, sm_draw_black(0.34 * rest), shadow_scale);
        sm_settings_shadow(ctx, r, SM_ST_WIN_RADIUS, 10.0, 26.0, sm_draw_black(0.22 * rest), shadow_scale);
    }
    if (lift > 0.01) {
        sm_settings_shadow(ctx, r, SM_ST_WIN_RADIUS, 4.0, 10.0, sm_draw_black(0.38 * lift), shadow_scale);
        sm_settings_shadow(ctx, r, SM_ST_WIN_RADIUS, 14.0, 28.0, sm_draw_black(0.46 * lift), shadow_scale);
        sm_settings_shadow(ctx, r, SM_ST_WIN_RADIUS, 26.0, 48.0, sm_draw_black(0.34 * lift), shadow_scale);
    }

    /* Dark outer hairline, like macOS dark windows. */
    sm_settings_stroke_inside(ctx, NSInsetRect(r, -px, -px), SM_ST_WIN_RADIUS + px, px, sm_draw_black(0.68));

    /* Clipped window surface and contents. */
    CGPathRef clip = sm_settings_create_round_path(r, SM_ST_WIN_RADIUS);
    if (clip != NULL) {
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, clip);
        CGContextClip(ctx);
        sm_draw_set_fill(ctx, surface);
        CGContextFillRect(ctx, NSRectToCGRect(r));

        CGFloat contentAlpha = sm_draw_clamp01(1.0 - behind * 1.35);
        if (contentAlpha > 0.01 && r.size.height > 18.0) {
            CGContextSaveGState(ctx);
            if (contentAlpha < 0.99) {
                CGContextSetAlpha(ctx, contentAlpha);
                CGContextBeginTransparencyLayer(ctx, NULL);
            }
            BOOL lit = focused && behind < 0.5;
            if (ws == 0 && slot == 0) {
                sm_stage_draw_safari(ctx, r, lit, lift > 0.5);
            } else if (ws == 0) {
                sm_stage_draw_terminal(ctx, r, lit);
            } else if (slot == 0) {
                sm_stage_draw_notes(ctx, r, lit);
            } else {
                sm_stage_draw_mail(ctx, r, lit);
            }
            if (contentAlpha < 0.99) {
                CGContextEndTransparencyLayer(ctx);
            }
            CGContextRestoreGState(ctx);

            /* Soft bottom fade where contents run close to the edge. */
            CGFloat fadeH = fmin(18.0, r.size.height * 0.25);
            CGContextSaveGState(ctx);
            CGContextClipToRect(ctx, CGRectMake(r.origin.x, NSMaxY(r) - fadeH, r.size.width, fadeH));
            sm_settings_vertical_gradient(ctx, sm_settings_alpha(surface, 0.0), surface, NSMaxY(r) - fadeH, NSMaxY(r));
            CGContextRestoreGState(ctx);
        }

        /* Pose veil: tucked pale sheet edge, covered under float, or calm unfocused. */
        SmDrawColor veil = sm_draw_black(0.0);
        if (behind > 0.01) {
            veil = sm_draw_white(0.09 * behind);
        } else if (!focused) {
            veil = sm_draw_black(mode == SM_ONBOARDING_DEMO_FLOATED ? 0.34 : 0.20);
        }
        if (veil.a > 0.002) {
            sm_draw_set_fill(ctx, veil);
            CGContextFillRect(ctx, NSRectToCGRect(r));
        }
        CGContextRestoreGState(ctx);
        CGPathRelease(clip);
    }

    /* Top-lit inner rim + subtle focus or lifted ring. */
    sm_settings_rim(ctx, r, SM_ST_WIN_RADIUS,
        sm_draw_white(behind > 0.5 ? 0.30 : 0.17), sm_draw_white(0.10));
    if (lift > 0.05) {
        sm_settings_stroke_inside(ctx, r, SM_ST_WIN_RADIUS, 1.0, sm_draw_white(0.20 * lift));
    } else if (focused && behind < 0.5) {
        sm_settings_stroke_inside(ctx, r, SM_ST_WIN_RADIUS, 1.0, sm_draw_rgb(0x9BC4FF, 0.32));
    }
}

static void sm_stage_draw_menu_bar(CGContextRef ctx, const SmOnboardingStagePose *pose) {
    sm_draw_set_fill(ctx, sm_draw_black(0.24));
    CGContextFillRect(ctx, CGRectMake(0.0, 0.0, SM_OB_SCREEN_W, SM_ST_MENU_H));
    sm_settings_hairline(ctx, 0.0, SM_ST_MENU_H, SM_OB_SCREEN_W, sm_draw_white(0.06));

    CGFloat cy = SM_ST_MENU_H / 2.0;
    SmDrawColor white = sm_draw_white(0.92);
    SmDrawColor glyph = sm_draw_white(0.88);
    sm_settings_symbol(ctx, @"apple.logo", NSMakeRect(9.0, cy - 3.8, 7.0, 7.2), 6.2, NSFontWeightSemibold, white);

    uint8_t ws = pose->workspace > 0u ? 1u : 0u;
    uint8_t slot = pose->desks[ws].focus > 0u ? 1u : 0u;
    NSString *appName = sm_stage_app_title(ws, slot);
    NSFont *nameFont = sm_settings_font(5.8, NSFontWeightBold);
    NSFont *menuFont = sm_settings_font(5.8, NSFontWeightRegular);
    CGFloat x = 23.0;
    CGFloat nw = sm_draw_text_width(appName, nameFont);
    sm_settings_text_line(appName, nameFont, white, x, cy, nw + 2.0, SmSettingsAlignLeft);
    x += nw + 8.5;

    NSArray<NSString *> *menus = nil;
    if (ws == 0 && slot == 0) {
        menus = @[ @"File", @"Edit", @"View", @"History", @"Bookmarks", @"Window", @"Help" ];
    } else if (ws == 0) {
        menus = @[ @"Shell", @"Edit", @"View", @"Window", @"Help" ];
    } else if (slot == 0) {
        menus = @[ @"File", @"Edit", @"Format", @"View", @"Window", @"Help" ];
    } else {
        menus = @[ @"File", @"Edit", @"View", @"Mailbox", @"Message", @"Window", @"Help" ];
    }
    for (NSString *m in menus) {
        CGFloat mw = sm_draw_text_width(m, menuFont);
        if (x + mw > SM_OB_SCREEN_W - 115.0) {
            break;
        }
        sm_settings_text_line(m, menuFont, sm_draw_white(0.86), x, cy, mw + 2.0, SmSettingsAlignLeft);
        x += mw + 8.0;
    }

    /* Right status items + clock */
    NSString *clock = @"Tue 2:11 PM";
    CGFloat cw = sm_draw_text_width(clock, menuFont);
    CGFloat rx = SM_OB_SCREEN_W - 9.0 - cw;
    sm_settings_text_line(clock, menuFont, white, rx, cy, cw + 2.0, SmSettingsAlignRight);
    rx -= 12.0;
    sm_settings_symbol(ctx, @"switch.2", NSMakeRect(rx, cy - 3.0, 6.5, 6.0), 5.2, NSFontWeightMedium, glyph);
    rx -= 11.5;
    sm_settings_symbol(ctx, @"magnifyingglass", NSMakeRect(rx, cy - 3.0, 6.0, 6.0), 5.0, NSFontWeightMedium, glyph);
    rx -= 12.0;
    sm_settings_symbol(ctx, @"wifi", NSMakeRect(rx, cy - 3.0, 7.0, 6.0), 5.0, NSFontWeightMedium, glyph);
    rx -= 13.5;
    sm_settings_symbol(ctx, @"battery.100", NSMakeRect(rx, cy - 3.0, 8.5, 6.0), 5.2, NSFontWeightMedium, glyph);
}

static void sm_stage_draw_hud_screen(
    CGContextRef ctx, NSUInteger ws, SmOnboardingDemoDesk desk, SmSettingsPalette dark_pal, CGFloat shadow_scale
) {
    const CGFloat sw = 50.0;
    const CGFloat sh = 31.0;
    const CGFloat inset = 2.0;
    const CGFloat tileGap = 0.7;
    const CGFloat peek = 2.2;
    const CGFloat peekInset = 4.0;
    const CGFloat iconMax = 14.0;

    NSRect base = NSMakeRect(0.0, 0.0, sw, sh);
    sm_settings_round(ctx, base, 3.5, sm_draw_white(0.05), sm_draw_white(0.22));

    SmUnitFrame uf[2];
    sm_stage_unit_frames(desk, uf);
    CGFloat iw = sw - 2.0 * inset;
    CGFloat ih = sh - 2.0 * inset;
    NSRect placed[2];
    for (NSUInteger s = 0; s < 2; s++) {
        CGFloat tx = inset + uf[s].x * iw + tileGap;
        CGFloat ty = inset + uf[s].y * ih + tileGap;
        CGFloat tw = uf[s].w * iw - 2.0 * tileGap;
        CGFloat th = uf[s].h * ih - 2.0 * tileGap;
        if (uf[s].pose == 2u) {
            placed[s] = NSMakeRect(tx + peekInset, ty, tw - 2.0 * peekInset, th);
        } else if (desk.mode == SM_ONBOARDING_DEMO_FULLSCREEN) {
            placed[s] = NSMakeRect(tx, ty + peek, tw, th - peek);
        } else {
            placed[s] = NSMakeRect(tx, ty, tw, th);
        }
    }

    NSUInteger focus = desk.focus > 0u ? 1u : 0u;
    NSUInteger order[2] = { 1u - focus, focus };
    for (int k = 0; k < 2; k++) {
        NSUInteger s = order[k];
        NSRect tr = placed[s];
        if (uf[s].pose == 1u) {
            sm_settings_shadow(ctx, tr, 2.5, 1.0, 3.0, sm_draw_black(0.60), shadow_scale);
            sm_settings_round(ctx, tr, 2.5, sm_draw_rgb(0x4E5058, 1.0), sm_draw_white(0.34));
        } else if (uf[s].pose == 2u) {
            sm_settings_fill_round(ctx, tr, 2.0, sm_draw_white(0.07));
        } else {
            sm_settings_fill_round(ctx, tr, 2.0, sm_draw_white(0.12));
        }

        CGFloat sz = 0.0;
        CGFloat alpha = 1.0;
        CGFloat ix = 0.0;
        CGFloat iy = 0.0;
        if (desk.mode == SM_ONBOARDING_DEMO_FULLSCREEN) {
            NSRect front = placed[focus];
            CGFloat big = fmax(4.0, fmin(iconMax, fmin(front.size.width, front.size.height) - 3.0));
            CGFloat small = big * 0.62;
            CGFloat left = front.origin.x + (front.size.width - (big + 2.0 + small)) / 2.0;
            CGFloat mid = NSMidY(front);
            if (s == focus) {
                sz = big;
                alpha = 1.0;
                ix = left;
                iy = mid - big / 2.0;
            } else {
                sz = small;
                alpha = 0.55;
                ix = left + big + 2.0;
                iy = mid - small / 2.0;
            }
        } else {
            sz = fmax(4.0, fmin(iconMax, fmin(tr.size.width, tr.size.height) - 3.0));
            ix = NSMidX(tr) - sz / 2.0;
            iy = NSMidY(tr) - sz / 2.0;
        }
        sm_settings_draw_bundle_icon(ctx, sm_stage_bundle(ws, s), NSMakeRect(ix, iy, sz, sz), dark_pal, alpha);
    }
}

static void sm_stage_draw_hud(CGContextRef ctx, const SmOnboardingStagePose *pose, CGFloat shadow_scale) {
    const CGFloat sw = 50.0;
    const CGFloat sh = 31.0;
    const CGFloat small = 0.62;
    const CGFloat gap = 6.0;
    const CGFloat edge = 6.0;
    const CGFloat pad = 2.5;
    const CGFloat hudH = sh + 2.0 * pad + 6.0;
    const CGFloat hudW = 2.0 * edge + sw * (1.0 + small) + gap;
    const CGFloat rest = 9.0;

    NSRect cap = NSMakeRect((SM_OB_SCREEN_W - hudW) / 2.0, SM_OB_SCREEN_H - rest - hudH, hudW, hudH);
    sm_settings_shadow(ctx, cap, 9.0, 1.0, 2.0, sm_draw_black(0.45), shadow_scale);
    sm_settings_shadow(ctx, cap, 9.0, 6.0, 16.0, sm_draw_black(0.45), shadow_scale);
    sm_settings_round(ctx, cap, 9.0, sm_draw_rgb(0x1B1B20, 0.90), sm_draw_white(0.16));

    CGFloat t = sm_draw_clamp01(pose->workspace_pos);
    CGFloat s0 = 1.0 + (small - 1.0) * t;
    CGFloat s1 = small + (1.0 - small) * t;
    CGFloat x0 = edge;
    CGFloat x1 = edge + sw * s0 + gap;
    CGFloat markerX = x0 + (x1 - x0) * t;
    NSRect marker = NSMakeRect(cap.origin.x + markerX - pad, cap.origin.y + (hudH - sh) / 2.0 - pad,
        sw + 2.0 * pad, sh + 2.0 * pad);
    sm_settings_round(ctx, marker, 5.5, sm_draw_white(0.10), sm_draw_white(0.18));

    SmSettingsPalette darkPal = sm_settings_palette(NO);
    const CGFloat xs[2] = { x0, x1 };
    const CGFloat scales[2] = { s0, s1 };
    const CGFloat alphas[2] = { 1.0 - 0.5 * t, 0.5 + 0.5 * t };
    for (NSUInteger i = 0; i < 2; i++) {
        CGFloat sc = scales[i];
        CGFloat cx = cap.origin.x + xs[i] + sw * sc / 2.0;
        CGFloat cy = cap.origin.y + hudH / 2.0;
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, cx, cy);
        CGContextScaleCTM(ctx, sc, sc);
        CGContextTranslateCTM(ctx, -sw / 2.0, -sh / 2.0);
        if (alphas[i] < 0.99) {
            CGContextSetAlpha(ctx, alphas[i]);
            CGContextBeginTransparencyLayer(ctx, NULL);
        }
        sm_stage_draw_hud_screen(ctx, i, pose->desks[i], darkPal, shadow_scale * sc);
        if (alphas[i] < 0.99) {
            CGContextEndTransparencyLayer(ctx);
        }
        CGContextRestoreGState(ctx);
    }
}

void sm_onboarding_draw_stage(
    CGContextRef ctx, NSPoint origin, const SmOnboardingStagePose *pose,
    SmSettingsPalette pal, CGFloat shadow_scale
) {
    if (ctx == NULL || pose == NULL) {
        return;
    }
    NSRect display = NSMakeRect(origin.x, origin.y, SM_OB_STAGE_W, SM_OB_STAGE_H);
    CGFloat shade = pal.is_light ? 0.40 : 1.0;
    sm_settings_shadow(ctx, display, SM_OB_STAGE_RADIUS, 2.0, 6.0, sm_draw_black(0.42 * shade), shadow_scale);
    sm_settings_shadow(ctx, display, SM_OB_STAGE_RADIUS, 14.0, 34.0, sm_draw_black(0.52 * shade), shadow_scale);
    sm_settings_fill_round(ctx, display, SM_OB_STAGE_RADIUS, sm_draw_rgb(0x0B0B0E, 1.0));
    sm_settings_rim(ctx, display, SM_OB_STAGE_RADIUS, sm_draw_white(0.30), sm_draw_white(0.07));

    NSRect screen = NSInsetRect(display, SM_OB_STAGE_BEZEL, SM_OB_STAGE_BEZEL);
    CGPathRef clip = sm_settings_create_round_path(screen, SM_OB_SCREEN_RADIUS);
    if (clip == NULL) {
        return;
    }
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, clip);
    CGContextClip(ctx);
    CGContextTranslateCTM(ctx, screen.origin.x, screen.origin.y);

    sm_stage_draw_wallpaper(ctx, pose->workspace_pos, pose->reduce_motion);

    /* Workspaces: slide horizontally (or show only active under Reduce Motion). */
    CGFloat t = sm_draw_clamp01(pose->workspace_pos);
    for (NSUInteger i = 0; i < 2; i++) {
        if (pose->reduce_motion && i != pose->workspace) {
            continue;
        }
        CGFloat dist = fabs((CGFloat)i - t);
        if (dist >= 0.999) {
            continue;
        }
        CGFloat sc = 1.0 - (1.0 - SM_ST_AWAY_SCALE) * dist;
        CGFloat alpha = 1.0 - (1.0 - SM_ST_AWAY_ALPHA) * dist;
        CGFloat wx = ((CGFloat)i - t) * SM_OB_SCREEN_W;
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, wx + SM_OB_SCREEN_W / 2.0, SM_OB_SCREEN_H / 2.0);
        CGContextScaleCTM(ctx, sc, sc);
        CGContextTranslateCTM(ctx, -SM_OB_SCREEN_W / 2.0, -SM_OB_SCREEN_H / 2.0);
        if (alpha < 0.99) {
            CGContextSetAlpha(ctx, alpha);
            CGContextBeginTransparencyLayer(ctx, NULL);
        }
        SmOnboardingDemoDesk desk = pose->desks[i];
        NSUInteger focus = desk.focus > 0u ? 1u : 0u;
        NSUInteger behindSlot = 1u - focus;
        sm_stage_draw_window(ctx, i, behindSlot, pose->rects[i][behindSlot], desk.mode,
            NO, pose->lift[i][behindSlot], pose->behind[i][behindSlot], shadow_scale * sc);
        sm_stage_draw_window(ctx, i, focus, pose->rects[i][focus], desk.mode,
            YES, pose->lift[i][focus], pose->behind[i][focus], shadow_scale * sc);
        if (alpha < 0.99) {
            CGContextEndTransparencyLayer(ctx);
        }
        CGContextRestoreGState(ctx);
    }

    sm_stage_draw_menu_bar(ctx, pose);
    sm_stage_draw_hud(ctx, pose, shadow_scale);

    CGContextRestoreGState(ctx);
    CGPathRelease(clip);
}

/* ------------------------------------------------------------------------- */
/* Pure test hook (zero windows, zero NSApp)                                 */
/* ------------------------------------------------------------------------- */

SM_TEST_HOOK int32_t spaceman_mac_test_onboarding_stage(
    uint8_t mode, uint8_t a, uint8_t b,
    uint8_t *out, uint64_t out_cap,
    uint64_t *out_len
) {
    if (out_len == NULL || (out == NULL && out_cap > 0u)) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        if (mode == 0u) {
            if (a > SM_ONBOARDING_DEMO_FULLSCREEN || b > 1u) {
                return SM_ERR_INVALID;
            }
            SmOnboardingDemoDesk desk = { a, b };
            SmUnitFrame frames[2];
            sm_stage_unit_frames(desk, frames);
            SmBuf buf;
            sm_buf_init(&buf, false);
            for (size_t i = 0; i < 2u; i++) {
                sm_buf_put_f64(&buf, (double)frames[i].x);
                sm_buf_put_f64(&buf, (double)frames[i].y);
                sm_buf_put_f64(&buf, (double)frames[i].w);
                sm_buf_put_f64(&buf, (double)frames[i].h);
                sm_buf_put_u8(&buf, frames[i].pose);
            }
            if (buf.oom) {
                sm_buf_free(&buf);
                return SM_ERR_FAILED;
            }
            *out_len = (uint64_t)buf.len;
            if ((uint64_t)buf.len > out_cap) {
                sm_buf_free(&buf);
                return SM_ERR_BUFFER_TOO_SMALL;
            }
            if (buf.len > 0u) {
                memcpy(out, buf.data, buf.len);
            }
            sm_buf_free(&buf);
            return SM_OK;
        }
        if (mode == 1u) {
            if (a > 1u || b > 1u) {
                return SM_ERR_INVALID;
            }
            NSString *bundle = sm_stage_bundle((NSUInteger)a, (NSUInteger)b);
            NSData *utf8 = [bundle dataUsingEncoding:NSUTF8StringEncoding];
            if (utf8 == nil) {
                return SM_ERR_FAILED;
            }
            size_t len = (size_t)utf8.length;
            *out_len = (uint64_t)len;
            if ((uint64_t)len > out_cap) {
                return SM_ERR_BUFFER_TOO_SMALL;
            }
            if (len > 0u && out != NULL) {
                const void *bytes = utf8.bytes;
                if (bytes != NULL) {
                    memcpy(out, bytes, len);
                }
            }
            return SM_OK;
        }
        return SM_ERR_INVALID;
    }
}
