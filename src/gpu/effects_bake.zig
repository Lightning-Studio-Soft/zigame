//! **Running a box of smoke or fire once, to bake a sheet from it**
//! (docs/EFFECTS.md -> "Baking a sheet"): the graphics card moves the air, and
//! each frame comes back to the processor to be drawn (`effects/bake.zig`).
//! For the tool that is asked for a sheet: it waits for the card.
const std = @import("std");
const wgpu = @import("wgpu");
const buffers = @import("effects_buffers.zig");
const effects_fluid = @import("effects_fluid.zig");
const submit = @import("submit.zig");
const bake_mod = @import("../effects/bake.zig");
const six_way = @import("../effects/six_way.zig");

const Allocator = std.mem.Allocator;
pub const Flow = effects_fluid.Flow;
pub const How = bake_mod.How;
pub const Sheet = bake_mod.Sheet;

/// The sheet of `flow`; the caller frees it.
pub fn bake(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, instance: wgpu.WGPUInstance, flow: *const Flow, how: *const bake_mod.How) !bake_mod.Sheet {
    try how.check();
    if (!flow.fits()) return error.BadSheet;
    var solver = effects_fluid.Solver.init(device, queue);
    defer solver.deinit();
    var air = effects_fluid.Air.init(&solver, flow.cells);
    defer air.deinit();
    var sheet = try bake_mod.Sheet.init(allocator, how);
    errdefer sheet.deinit(allocator);
    const count = flow.count();
    const both = try allocator.alloc(f32, count * 2);
    defer allocator.free(both);
    // What only smokes is hot to rise, not to shine.
    var burns = false;
    for (flow.sources[0..flow.source_count]) |*source| burns = burns or source.fuel > 0;
    var at: u32 = 0;
    for (0..how.frames() + how.seam) |number| {
        const until = how.stepOf(@intCast(number));
        while (at < until) {
            const encoder = buffers.newEncoder(device, "effects bake");
            for (0..@min(until - at, effects_fluid.most_steps)) |_| {
                air.step(&solver, encoder, flow, 1.0 / 60.0, &.{});
                at += 1;
            }
            // A step that is missing is a hole in the sheet, and what is written to a file stays.
            if (!submit.submitEncoderChecked(queue, encoder, "effects bake")) return error.CardRefused;
            air.submitted();
        }
        const stuff = try air.read(allocator, instance, .stuff);
        defer allocator.free(stuff);
        for (both[0..count], both[count..], 0..) |*thick, *hot, cell| {
            thick.* = stuff[cell * 4];
            hot.* = if (burns) stuff[cell * 4 + 1] else 0;
        }
        try bake_mod.drawFrame(allocator, &sheet, how, @intCast(number), &.{
            .width = flow.cells[0],
            .height = flow.cells[1],
            .depth = flow.cells[2],
            .density = both[0..count],
            .heat = both[count..],
        });
    }
    sheet.finish();
    return sheet;
}
