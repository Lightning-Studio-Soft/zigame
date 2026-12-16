//! **The free checks before anything is sent** (D44 → 3: free steps run
//! unasked; docs/ASSETS.md → "Tripo"). Local only: the pictures are read and
//! measured, nothing reaches the network. The rules are CharLab's, learnt the
//! paid way (`tools/split_views.py`, `057-assemble-parts/ref_check.py`): the
//! views of one subject in one pose, at one scale and in one light, on a
//! transparent background, at least 1024 px; check the drawings agree before
//! paying for a model of them.
//!
//! A **problem** stops `tripo_generate` (Tripo would refuse it, or make a
//! model nobody can use); a **warning** is said and the person decides.
//! Only PNG is measured (the engine's own decoder); a JPEG or WebP is sent as
//! it is, with a warning that it was not checked.
//!
//! A **sheet** is the four views side by side on one transparent picture
//! (front, left, back, right — `split_views.py`'s row layout): `splitSheet`
//! finds them by the columns that hold the subject and cuts each out at the
//! sheet's own scale, so the views keep one scale by construction.
const std = @import("std");
const png = @import("../image/png.zig");
const presets = @import("presets.zig");
const client = @import("client.zig");

const Allocator = std.mem.Allocator;

/// Below this on the short side, Tripo cannot see enough: refused.
pub const min_side_px: u32 = 256;
/// Below this, a warning: CharLab's sheets are cut at 1024 at least.
pub const good_side_px: u32 = 1024;
/// Alpha above this is the subject.
pub const solid_alpha: u8 = 128;
/// Views whose subjects differ in height by more than this (a fraction of
/// the front's) are at different scales: refused.
pub const height_problem: f32 = 0.06;
/// …and by more than this, a warning.
pub const height_warning: f32 = 0.02;
/// Feet lines further apart than this (a fraction of the height): a warning.
pub const feet_warning: f32 = 0.03;

pub const Severity = enum { problem, warning };

pub const Finding = struct {
    severity: Severity,
    /// The picture it is about ("front", "image", "sheet"), or "" for all.
    about: []const u8,
    sentence: []const u8,
};

/// Where the subject is in a picture, in pixels (right and bottom exclusive).
pub const Box = struct {
    left: u32,
    top: u32,
    right: u32,
    bottom: u32,

    pub fn height(self: Box) u32 {
        return self.bottom - self.top;
    }

    pub fn width(self: Box) u32 {
        return self.right - self.left;
    }
};

/// What a PNG measured.
pub const Measure = struct {
    width: u32,
    height: u32,
    /// It has transparency where the background is (its four corners).
    transparent: bool,
    /// Where its solid pixels are; null when there are none.
    subject: ?Box,
};

/// Measure decoded RGBA pixels.
pub fn measureImage(image: png.Image) Measure {
    const corners = [_][2]u32{ .{ 0, 0 }, .{ image.width - 1, 0 }, .{ 0, image.height - 1 }, .{ image.width - 1, image.height - 1 } };
    var transparent = true;
    for (corners) |corner| {
        if (alphaAt(image, corner[0], corner[1]) > 16) transparent = false;
    }
    var box: ?Box = null;
    var y: u32 = 0;
    while (y < image.height) : (y += 1) {
        var x: u32 = 0;
        while (x < image.width) : (x += 1) {
            if (alphaAt(image, x, y) <= solid_alpha) continue;
            if (box) |*found| {
                found.left = @min(found.left, x);
                found.right = @max(found.right, x + 1);
                found.bottom = y + 1;
            } else box = .{ .left = x, .top = y, .right = x + 1, .bottom = y + 1 };
        }
    }
    // An opaque picture is all subject as far as alpha says: no box to
    // compare, which `checkPictures` says rather than guess.
    return .{ .width = image.width, .height = image.height, .transparent = transparent, .subject = if (transparent) box else null };
}

fn alphaAt(image: png.Image, x: u32, y: u32) u8 {
    return image.rgba[(@as(usize, y) * image.width + x) * 4 + 3];
}

/// One picture to send: its label, where it is, its bytes.
pub const Picture = struct {
    /// "image" for a prop's one picture, else the view's name.
    label: []const u8,
    /// Project-relative path, for sentences.
    path: []const u8,
    bytes: []const u8,
};

/// Check `pictures` for `input`, appending what was found to `findings`
/// (allocated in `arena`). Pure: no I/O.
pub fn checkPictures(arena: Allocator, input: presets.Input, pictures: []const Picture, findings: *std.ArrayList(Finding)) error{OutOfMemory}!void {
    var measures: [4]?Measure = @splat(null);
    for (pictures, 0..) |picture, index| {
        const measured = try checkOne(arena, picture, findings);
        if (index < measures.len) measures[index] = measured;
    }
    if (input == .views) {
        if (pictures.len == 0 or !std.mem.eql(u8, pictures[0].label, "front")) {
            try findings.append(arena, .{ .severity = .problem, .about = "", .sentence = "a views preset needs the front view: Tripo builds from it" });
        }
        if (pictures.len < 2) {
            try findings.append(arena, .{ .severity = .problem, .about = "", .sentence = "Tripo needs at least two views (front and one more); four (front, left, back, right) make the best model" });
        } else if (pictures.len < 4) {
            try findings.append(arena, .{ .severity = .warning, .about = "", .sentence = try std.fmt.allocPrint(arena, "{d} views: four (front, left, back, right) make the best model", .{pictures.len}) });
        }
        try checkAgreement(arena, pictures, measures[0..@min(pictures.len, measures.len)], findings);
    }
}

fn checkOne(arena: Allocator, picture: Picture, findings: *std.ArrayList(Finding)) error{OutOfMemory}!?Measure {
    const media = client.mediaType(picture.path) orelse {
        try findings.append(arena, .{ .severity = .problem, .about = picture.label, .sentence = try std.fmt.allocPrint(arena, "{s}: Tripo takes PNG, JPEG or WebP", .{picture.path}) });
        return null;
    };
    if (picture.bytes.len > client.max_upload_bytes) {
        try findings.append(arena, .{ .severity = .problem, .about = picture.label, .sentence = try std.fmt.allocPrint(arena, "{s} is {d} MB: Tripo takes 20 MB at most", .{ picture.path, picture.bytes.len >> 20 }) });
        return null;
    }
    if (!std.mem.eql(u8, media, "image/png")) {
        try findings.append(arena, .{ .severity = .warning, .about = picture.label, .sentence = try std.fmt.allocPrint(arena, "{s} is not a PNG, so zigame could not measure it: a PNG on a transparent background is checked before it is sent", .{picture.path}) });
        return null;
    }
    var image = png.decode(arena, picture.bytes) catch {
        try findings.append(arena, .{ .severity = .problem, .about = picture.label, .sentence = try std.fmt.allocPrint(arena, "{s} cannot be read as a PNG", .{picture.path}) });
        return null;
    };
    defer image.deinit(arena);
    const measured = measureImage(image);
    const short = @min(measured.width, measured.height);
    if (short < min_side_px) {
        try findings.append(arena, .{ .severity = .problem, .about = picture.label, .sentence = try std.fmt.allocPrint(arena, "{s} is {d}x{d}: too small for Tripo to see the subject (at least {d} px on the short side, {d} is best)", .{ picture.path, measured.width, measured.height, min_side_px, good_side_px }) });
    } else if (short < good_side_px) {
        try findings.append(arena, .{ .severity = .warning, .about = picture.label, .sentence = try std.fmt.allocPrint(arena, "{s} is {d}x{d}: {d} px on the short side or more makes a better model", .{ picture.path, measured.width, measured.height, good_side_px }) });
    }
    if (!measured.transparent) {
        try findings.append(arena, .{ .severity = .warning, .about = picture.label, .sentence = try std.fmt.allocPrint(arena, "{s} has a background: Tripo removes one itself, but the subject cut out on transparency keeps its outline (and lets zigame check the views agree)", .{picture.path}) });
    } else if (measured.subject) |box| {
        if (box.left == 0 or box.top == 0 or box.right == measured.width or box.bottom == measured.height) {
            try findings.append(arena, .{ .severity = .warning, .about = picture.label, .sentence = try std.fmt.allocPrint(arena, "the subject in {s} touches the edge of the picture: leave a margin all round", .{picture.path}) });
        }
    } else {
        try findings.append(arena, .{ .severity = .problem, .about = picture.label, .sentence = try std.fmt.allocPrint(arena, "{s} is transparent all over: there is nothing in it to make", .{picture.path}) });
    }
    return measured;
}

/// The views of one subject at one scale: their subjects stand the same
/// height with their feet on one line.
fn checkAgreement(arena: Allocator, pictures: []const Picture, measures: []const ?Measure, findings: *std.ArrayList(Finding)) error{OutOfMemory}!void {
    if (measures.len < 2) return;
    const front = measures[0] orelse return;
    const front_box = front.subject orelse return;
    const front_height: f32 = @floatFromInt(front_box.height());
    for (measures[1..], pictures[1..measures.len]) |maybe, picture| {
        const view = maybe orelse continue;
        const box = view.subject orelse continue;
        if (view.width != front.width or view.height != front.height) {
            try findings.append(arena, .{ .severity = .warning, .about = picture.label, .sentence = try std.fmt.allocPrint(arena, "{s} is {d}x{d} and the front {d}x{d}: views cut from one sheet at one scale agree by construction", .{ picture.path, view.width, view.height, front.width, front.height }) });
        }
        const height: f32 = @floatFromInt(box.height());
        const differs = @abs(height - front_height) / front_height;
        if (differs > height_problem) {
            try findings.append(arena, .{ .severity = .problem, .about = picture.label, .sentence = try std.fmt.allocPrint(arena, "the subject in {s} stands {d} px tall and the front's {d} px ({d:.0}% apart): the views are not at one scale, and Tripo would build a stretched model", .{ picture.path, box.height(), front_box.height(), differs * 100 }) });
        } else if (differs > height_warning) {
            try findings.append(arena, .{ .severity = .warning, .about = picture.label, .sentence = try std.fmt.allocPrint(arena, "the subject in {s} stands {d} px tall and the front's {d} px ({d:.0}% apart): views at one scale stand the same height", .{ picture.path, box.height(), front_box.height(), differs * 100 }) });
        }
        const feet_apart = @abs(@as(f32, @floatFromInt(box.bottom)) - @as(f32, @floatFromInt(front_box.bottom))) / front_height;
        if (feet_apart > feet_warning) {
            try findings.append(arena, .{ .severity = .warning, .about = picture.label, .sentence = try std.fmt.allocPrint(arena, "the subject's feet in {s} are on row {d} and the front's on row {d}: in one pose and scale they stand on one line", .{ picture.path, box.bottom, front_box.bottom }) });
        }
    }
}

/// Whether any finding stops the send.
pub fn anyProblem(findings: []const Finding) bool {
    for (findings) |finding| {
        if (finding.severity == .problem) return true;
    }
    return false;
}

/// The four views of a transparent sheet in a row, left to right (front,
/// left, back, right), each the columns its subject fills and the sheet's
/// full height; null when there are not four.
pub fn splitSheet(image: png.Image) ?[4]Box {
    if (image.width < 8 or image.height < 8) return null;
    // A column holds the subject when any pixel in it is solid. Gaps narrower
    // than this (between an arm and the body) are closed.
    const close = @max(3, image.width / 200);
    var runs: [64][2]u32 = undefined;
    var count: usize = 0;
    var start: ?u32 = null;
    var last_solid: u32 = 0;
    var x: u32 = 0;
    while (x <= image.width) : (x += 1) {
        const solid = x < image.width and columnSolid(image, x);
        if (solid) {
            if (start == null) start = x;
            last_solid = x;
        } else if (start) |begin| {
            if (x < image.width and x - last_solid <= close) continue;
            if (count == runs.len) return null;
            runs[count] = .{ begin, last_solid + 1 };
            count += 1;
            start = null;
        }
    }
    if (count < 4) return null;
    // The four widest, back in left-to-right order: stray specks are dropped.
    var widest: [4][2]u32 = undefined;
    var taken: [64]bool = @splat(false);
    for (&widest) |*slot| {
        var best: ?usize = null;
        for (runs[0..count], 0..) |run, index| {
            if (taken[index]) continue;
            if (best == null or run[1] - run[0] > runs[best.?][1] - runs[best.?][0]) best = index;
        }
        taken[best.?] = true;
        slot.* = runs[best.?];
    }
    std.mem.sort([2]u32, &widest, {}, struct {
        fn lessThan(_: void, a: [2]u32, b: [2]u32) bool {
            return a[0] < b[0];
        }
    }.lessThan);
    var boxes: [4]Box = undefined;
    for (widest, &boxes, 0..) |run, *box, index| {
        // Each view's own margin: half the gap to its neighbours, so a view
        // is cut with room round it and none of the next one.
        const left_room = if (index == 0) run[0] else (run[0] - widest[index - 1][1]) / 2;
        const right_room = if (index == 3) image.width - run[1] else (widest[index + 1][0] - run[1]) / 2;
        box.* = .{ .left = run[0] - left_room, .top = 0, .right = run[1] + right_room, .bottom = image.height };
    }
    return boxes;
}

fn columnSolid(image: png.Image, x: u32) bool {
    var y: u32 = 0;
    while (y < image.height) : (y += 1) {
        if (alphaAt(image, x, y) > solid_alpha) return true;
    }
    return false;
}

/// `box` of `image` as a PNG file image. Caller frees.
pub fn cropPng(allocator: Allocator, image: png.Image, box: Box) error{ OutOfMemory, InvalidSize, WriteFailed }![]u8 {
    const width = box.width();
    const height = box.height();
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    defer allocator.free(pixels);
    var y: u32 = 0;
    while (y < height) : (y += 1) {
        const from = ((@as(usize, box.top) + y) * image.width + box.left) * 4;
        const to = @as(usize, y) * width * 4;
        @memcpy(pixels[to .. to + @as(usize, width) * 4], image.rgba[from .. from + @as(usize, width) * 4]);
    }
    return png.encodeRgba(allocator, width, height, pixels);
}

test {
    _ = @import("check_tests.zig");
}
