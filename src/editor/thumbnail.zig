//! **A picture in a slot, one texel per physical pixel.**
//!
//! `dvui.image` hands the GPU the file as it is and lets the sampler shrink
//! it into the slot. The UI's sampler is bilinear with no mipmaps, so a
//! 128 x 96 thumbnail squeezed into 48 x 36 logical (84 x 63 physical at
//! 175 %) kept some one-pixel lines and lost their neighbours: a hairline grid
//! measured 0.73 to 1.49 of its ink (`thumbnail_tests.zig`). A browser
//! prefilters a picture it shows smaller; this does the same once: the PNG is
//! decoded and box-filtered (`image/resample.zig`) to exactly the slot's
//! physical pixels, letterboxed, uploaded, and drawn at that size, so the
//! sampler copies texel for pixel.
//!
//! The texture lives in dvui's own cache under a key made from the bytes'
//! address, their length and the physical size, so a new scale (or a new
//! interface size) makes a new texture and an unused one is freed by dvui at
//! the end of the frame it was not drawn in. The keying rule is the one dvui
//! itself uses for `imageFile` (`.ptr`): the caller's bytes keep one address
//! for as long as they mean one picture (`asset_thumbs`' and
//! `history_thumbs`' rule 3).
//!
//! A picture shown at its natural size (a screenshot in the chat) is the
//! design system's rule instead: `ds.imageNaturalSize` (dvui-ds
//! `helpers/image_size.zig`, the `viewers` stream's) divides the pixel size by
//! the scale. A thumbnail has a fixed slot, so it is resampled to fit it.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const png_codec = @import("../image/png.zig");
const resample = @import("../image/resample.zig");

/// Largest picture `draw` decodes. Thumbnails are a few hundred pixels a
/// side; a file past this draws nothing and the caller's placeholder shows.
pub const max_source_pixels: usize = 4096 * 4096;

/// The physical pixels a `slot` logical pixels big covers at `scale`.
pub fn physicalSize(slot: dvui.Size, scale: f32) struct { width: u32, height: u32 } {
    return .{
        .width = @intFromFloat(@max(1, @round(slot.w * scale))),
        .height = @intFromFloat(@max(1, @round(slot.h * scale))),
    };
}

/// Draw `png` fitted into a slot `slot` logical pixels big (aspect kept,
/// centred, transparent around it), as exactly the physical pixels the slot
/// covers. `opts` positions and rounds it; its size is the slot's. False
/// when the picture cannot be shown (bytes that are not a PNG, an empty or
/// huge one, no memory) — the caller draws its placeholder then.
pub fn draw(src: std.builtin.SourceLocation, png: []const u8, slot: dvui.Size, opts: dvui.Options) bool {
    const scale = ds.pixelScale();
    const size = physicalSize(slot, scale);
    const texture = textureFor(png, size.width, size.height) orelse return false;
    // the slot as whole physical pixels, so the drawn rect is the texture's
    const logical: dvui.Size = .{
        .w = @as(f32, @floatFromInt(size.width)) / scale,
        .h = @as(f32, @floatFromInt(size.height)) / scale,
    };
    _ = dvui.image(src, .{ .source = .{ .texture = texture } }, opts.override(.{
        .min_size_content = logical,
        .max_size_content = .size(logical),
    }));
    return true;
}

/// The cached texture of `png` at `width` x `height`, made on a miss.
fn textureFor(png: []const u8, width: u32, height: u32) ?dvui.Texture {
    var hasher = std.hash.Wyhash.init(0x7468756d62); // "thumb"
    hasher.update(std.mem.asBytes(&@intFromPtr(png.ptr)));
    hasher.update(std.mem.asBytes(&png.len));
    hasher.update(std.mem.asBytes(&width));
    hasher.update(std.mem.asBytes(&height));
    const key = hasher.final();
    if (dvui.textureGetCached(key)) |texture| return texture;

    const gpa = dvui.currentWindow().gpa;
    var image = png_codec.decode(gpa, png) catch return null;
    defer image.deinit(gpa);
    if (@as(usize, image.width) * image.height > max_source_pixels) return null;
    const fitted = resample.fit(gpa, image.rgba, image.width, image.height, width, height, .premultiplied) catch return null;
    defer gpa.free(fitted);
    const texture = dvui.Texture.fromPixelsPMA(@ptrCast(fitted), width, height, .linear) catch return null;
    dvui.textureAddToCache(key, texture);
    return texture;
}

test {
    _ = @import("thumbnail_tests.zig");
}
