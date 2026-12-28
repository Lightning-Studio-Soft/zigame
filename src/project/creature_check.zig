//! Only a sidecar opts a model into validation. Look for coats while scenes
//! are open. A sidecar with its own maps also works on an unused model.
const std = @import("std");
const Project = @import("project.zig").Project;
const asset_path = @import("../assets/asset_path.zig");
const places = @import("../creature/places.zig");
const check = @import("../creature/check.zig");
const Fur = @import("../components/fur.zig").Fur;
const Allocator = std.mem.Allocator;
const Text = []const u8;

pub const Pending = struct {
    arena: Allocator,
    files: std.StringArrayHashMapUnmanaged(bool) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    pub fn scan(arena: Allocator, project: *const Project) !Pending {
        var paths: std.ArrayList([]u8) = .empty;
        try @import("../assets/usage.zig").listFiles(arena, project, "assets", places.suffix, &paths);
        var result: Pending = .{ .arena = arena };
        for (paths.items) |file| try result.files.put(arena, file[0 .. file.len - places.suffix.len], false);
        return result;
    }
    pub fn worn(self: *Pending, project: *const Project, collector: anytype, mesh: Text, fur: *const Fur) error{OutOfMemory}!void {
        if (!fur.active() or self.files.count() == 0) return;
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const path = asset_path.normalize(&buffer, asset_path.parseRef(mesh).path) orelse return;
        const checked = self.files.getPtr(path) orelse return;
        const key = try std.fmt.allocPrint(self.arena, "{s}\x00{s}\x00{s}\x00{s}\x00{d}", .{ mesh, fur.partName(), fur.shapeMap(), fur.colorMap(), fur.length });
        if ((try self.seen.getOrPut(self.arena, key)).found_existing) return;
        const file = try std.mem.concat(self.arena, u8, &.{ path, places.suffix });
        const bytes = project.readFile(self.arena, file, places.max_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        const config = places.parse(self.arena, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        if (config.long != null or config.shape.len > 0 or config.color.len > 0) return;
        checked.* = true;
        try one(project, collector, file, .{ .model = mesh, .entity = true, .fur = fur });
    }
    pub fn finish(self: Pending, project: *const Project, collector: anytype) error{OutOfMemory}!void {
        for (self.files.keys(), self.files.values()) |path, checked| {
            if (checked) continue;
            const file = try std.mem.concat(self.arena, u8, &.{ path, places.suffix });
            try one(project, collector, file, .{ .model = path });
        }
    }
};

fn one(project: *const Project, collector: anytype, file: Text, input: check.Input) error{OutOfMemory}!void {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const result = check.run(scratch.allocator(), project, input) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(.err, file, null, "Cannot check {s} ({s}). Check the model, maps and creature.schema.json.", .{ input.model, @errorName(err) }),
    };
    for (result.findings) |row| {
        const place = row.where[0];
        try collector.add(if (row.state == .FAIL) .err else .warn, file, null, "{s} - {s}, {d:.3} {s} (limit {d:.3}) at {s} ({d:.3} {d:.3} {d:.3}). {s} Run check-creature for all places.", .{ row.part, row.what, row.value, row.unit, row.limit, place.bone, place.at[0], place.at[1], place.at[2], row.hint });
    }
    for (result.skipped) |why| if (std.mem.startsWith(u8, why, "Cannot compare") or std.mem.startsWith(u8, why, "No nose")) try collector.add(.warn, file, null, "{s}", .{why});
}
