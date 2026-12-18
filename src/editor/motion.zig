//! **Nothing in the editor changes on one frame** (docs/EDITOR.md → "Motion").
//! The one door the editor's panels come and go through: a sheet, a menu, a
//! pill or a notice asks `present` each frame whether it is wanted, and draws
//! while the answer is non-null — also after it was closed, which is its way
//! out — inside `ds.appear`, which fades it, rises it into place and makes it
//! inert on its way out (a click behind a closing sheet lands that frame).
//!
//! The durations are the design system's tokens (`ds.motion`): `fast` (100 ms)
//! for a menu or a pill, `normal` (200 ms) for a sheet or a page, eased with
//! the `default` curve. Under reduced motion (Settings → General →
//! Appearance, `editor.json`'s `reduced_motion`) every one of them shows its
//! last state on the first frame. Nothing here asks for a frame unless
//! something is moving.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");

/// How long a kind of panel takes to come or go.
pub const Kind = enum {
    /// A sheet over the picture, a page of one.
    sheet,
    /// A menu, a popover, a pill, a one-line notice.
    menu,

    pub fn duration(self: Kind) i32 {
        return switch (self) {
            .sheet => ds.motion.normal,
            .menu => ds.motion.fast,
        };
    }
};

/// The stable id of a named panel: the same every frame and in every pass.
pub fn id(comptime name: []const u8) dvui.Id {
    return comptime @fromBackingInt(@intCast(std.hash.Fnv1a_64.hash("zigame.motion." ++ name)));
}

/// Where panel `name` is this frame: null when there is nothing to draw.
/// Draw it inside `ds.appear(p)` while non-null.
pub fn present(comptime name: []const u8, shown: bool, kind: Kind) ?ds.anim.Presence {
    return ds.anim.presence(id(name), "present", shown, .{ .duration = kind.duration() });
}

/// The same for a panel there are several of (a row's menu, a lane's tile).
pub fn presentKeyed(comptime name: []const u8, key: usize, shown: bool, kind: Kind) ?ds.anim.Presence {
    return ds.anim.presence(dvui.Id.extendId(id(name), @src(), key), "present", shown, .{ .duration = kind.duration() });
}

/// True while every animation is still (the person's choice, or a test's).
pub fn reduced() bool {
    return ds.motion.reduced();
}

/// A value eased toward `target` over `kind`'s duration: the inspect drawer's
/// slide, a page's cross-fade. `ds.anim.float` keyed by a name.
pub fn ease(comptime name: []const u8, target: f32, kind: Kind) f32 {
    return ds.anim.float(id(name), "ease", target, .{ .duration = kind.duration() });
}

/// **A page switched to fades in** (`ds.motion.normal`): call it each frame
/// with the page shown, before drawing the page, and `restore()` after. Only a
/// change of page while the holder is drawn fades: the page a sheet opens on
/// comes in with the sheet, not after it. A page left half-faded for another
/// starts the new one from nothing (it is new content, not a reversal).
pub fn pageFade(comptime name: []const u8, page: usize) ds.Opacity {
    const key = id(name);
    const last = dvui.dataGet(null, key, "page", usize);
    dvui.dataSet(null, key, "page", page);
    if (last != null and last.? != page and !reduced()) {
        dvui.animation(key, "page_fade", .{
            .start_val = 0,
            .end_val = 1,
            .end_time = Kind.sheet.duration(),
            .easing = ds.motion.default,
        });
    }
    var phase: f32 = 1;
    if (dvui.animationGet(key, "page_fade")) |running| {
        phase = std.math.clamp(running.value(), 0, 1);
        dvui.refresh(null, @src(), key);
    }
    return ds.withOpacity(phase);
}

/// **Fade in on the frame it first draws**, for something whose way out is
/// its caller's business (a line the chat lays out, a pill whose words go
/// with a drag): call it every frame it is drawn and `restore()` after. Once
/// a frame goes by without it, dvui forgets the state and the next showing
/// fades in again.
pub fn fadeIn(comptime name: []const u8, kind: Kind) ds.Opacity {
    const phase = if (present(name, true, kind)) |shown| shown.phase else 1;
    return ds.withOpacity(phase);
}
