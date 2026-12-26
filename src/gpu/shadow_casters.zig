//! **Which kept draws throw a shadow, and which of them stand still**
//! (docs/RENDERING.md → "Kept shadow maps"). A shadow map that is kept holds the
//! casters that stand still; the others are drawn over it every frame. So each
//! row of `gpu/kept_draws.zig` that throws a shadow is in one of two layers:
//!
//! - `still`: it is in the kept maps. When it goes, or another mesh stands
//!   there, `changes` says where, and only that part of a map is drawn again;
//! - `restless`: it moved less than `rest_frames` ago. It is in no kept map, so
//!   moving on costs them nothing. Once it has come to rest it joins the others.
//!
//! The table calls `touch` for every row whose shadow may be another; once a
//! frame's draws are collected `settle` looks at those rows, and at nothing
//! else. Which layer a row is in only ever changes what a frame costs, never
//! what it shows.
const std = @import("std");
const air_moves = @import("air_moves.zig");
const caster_changes = @import("caster_changes.zig");
const culling = @import("culling.zig");

const Allocator = std.mem.Allocator;

/// Frames a caster has to stand still before the kept maps take it in.
pub const rest_frames = 24;
/// Those that came to rest are taken in together, this many frames apart.
const settle_every = 8;

pub const Layer = enum(u8) { none, still, restless };

/// What the table says of a row now (`Kept.shadowThrown`).
pub const Thrown = struct {
    box: culling.Box,
    /// Another number for another mesh or another place in it.
    batch: u32,
    /// The numbers of its world matrix.
    model: [16]f32,
    /// Whether its material says which of its pixels throw the shadow.
    by_material: bool,
    /// Glass: only the rain finds it in a map, the light does not.
    lets_light: bool = false,
};

const Row = struct {
    layer: Layer = .none,
    /// It keeps light off, as glass does not.
    dark: bool = false,
    /// Waiting in `touched`.
    touched: bool = false,
    /// The frame it last moved in.
    moved: u32 = 0,
    batch: u32 = 0,
    model: [16]f32 = @splat(0),
    box: culling.Box = .{ .min = @splat(0), .max = @splat(0) },
};

pub const Casters = struct {
    rows: std.MultiArrayList(Row) = .empty,
    touched: std.ArrayList(u32) = .empty,
    /// The rows of the `restless` layer, in no order.
    restless: std.ArrayList(u32) = .empty,
    /// How many are in the `still` layer.
    still: u32 = 0,
    /// Where the `still` layer changed.
    changes: caster_changes.Log = .{},
    /// The casters that move, each for as long as it goes on: what a fog that
    /// remembers asks (`air_moves.zig`).
    moves: air_moves.Moves = .{},
    /// The table was made anew: what comes with it was there before.
    anew: bool = true,
    /// Another number whenever another set of rows is in a layer, or a row of
    /// it has another mesh, or is cut out by other pictures than before
    /// (`kept_draws.Kept.renewPictures`).
    members: u64 = 0,
    frame: u32 = 0,

    pub fn deinit(self: *Casters, allocator: Allocator) void {
        self.rows.deinit(allocator);
        self.touched.deinit(allocator);
        self.restless.deinit(allocator);
        self.changes.deinit(allocator);
        self.moves.deinit(allocator);
        self.* = undefined;
    }

    /// The table forgets every row; `owners` still knows whose each is (`air_moves.Moves.wait`).
    pub fn clear(self: *Casters, owners: anytype) void {
        self.moves.wait(owners);
        self.rows.clearRetainingCapacity();
        self.touched.clearRetainingCapacity();
        self.restless.clearRetainingCapacity();
        self.still = 0;
        self.members += 1;
        self.changes.lose();
        self.anew = true;
    }

    pub fn layerOf(self: *const Casters, row: u32) Layer {
        return if (row < self.rows.len) self.rows.items(.layer)[row] else .none;
    }

    /// The shadow of `row` may be another than it was.
    pub fn touch(self: *Casters, allocator: Allocator, row: u32) void {
        self.hear(allocator, row) catch {
            // Without memory to say which: any of them.
            self.changes.lose();
        };
    }

    /// `row` is given to another caster: what the one before did is none of its doing.
    pub fn handOver(self: *Casters, allocator: Allocator, row: u32) void {
        if (self.layerOf(row) != .none) self.gone(allocator, row, self.rows.items(.box)[row]);
    }

    /// The shadow of `row` goes from `box`. Glass had none, but may have been a door before.
    fn gone(self: *Casters, allocator: Allocator, row: u32, box: culling.Box) void {
        if (self.rows.items(.dark)[row] or self.moves.knows(row)) self.moves.gone(allocator, row, box);
    }

    fn hear(self: *Casters, allocator: Allocator, row: u32) Allocator.Error!void {
        if (row >= self.rows.len) {
            const before = self.rows.len;
            try self.rows.resize(allocator, @max(@as(usize, row) + 1, before + before / 2));
            for (before..self.rows.len) |index| self.rows.set(index, .{});
        }
        const touched = &self.rows.items(.touched)[row];
        if (touched.*) return;
        try self.touched.append(allocator, row);
        touched.* = true;
    }

    /// Put every touched row in its layer. `table.shadowThrown(row)` is its
    /// shadow now, or null when it throws none of the table's own.
    pub fn settle(self: *Casters, allocator: Allocator, table: anytype) Allocator.Error!void {
        self.frame +%= 1;
        self.moves.next();
        const rows = self.rows.slice();
        try self.restless.ensureUnusedCapacity(allocator, self.touched.items.len);
        const before = .{ self.still, self.restless.items.len };
        var other = false;
        for (self.touched.items) |row| {
            rows.items(.touched)[row] = false;
            const layer = &rows.items(.layer)[row];
            const now: ?Thrown = table.shadowThrown(row);
            const known = layer.* != .none;
            const box = rows.items(.box)[row];
            if (now) |thrown| {
                const dark = !thrown.lets_light or (known and rows.items(.dark)[row]);
                rows.items(.dark)[row] = !thrown.lets_light;
                const batch_changed = !known or rows.items(.batch)[row] != thrown.batch;
                const moved = known and !std.mem.eql(f32, &rows.items(.model)[row], &thrown.model);
                rows.items(.box)[row] = thrown.box;
                rows.items(.batch)[row] = thrown.batch;
                rows.items(.model)[row] = thrown.model;
                other = other or batch_changed;
                if (moved) rows.items(.moved)[row] = self.frame;
                if (!known and self.anew) {
                    self.moves.standsAnew(allocator, row, thrown.box);
                } else if (dark and (moved or batch_changed or thrown.by_material)) self.moves.moved(allocator, row, if (known) box else thrown.box, thrown.box);
                switch (layer.*) {
                    .none => {
                        self.join(allocator, row, thrown.box);
                    },
                    .still => if (moved) {
                        self.changes.note(allocator, box);
                        self.still -= 1;
                        layer.* = .restless;
                        self.restless.appendAssumeCapacity(row);
                        other = true;
                    } else if (batch_changed or thrown.by_material) {
                        self.changes.note(allocator, box);
                        // Another mesh may be larger than the one before.
                        if (!std.meta.eql(box, thrown.box)) self.changes.note(allocator, thrown.box);
                    },
                    .restless => {},
                }
            } else switch (layer.*) {
                .none => {},
                .still => {
                    self.gone(allocator, row, box);
                    self.changes.note(allocator, box);
                    self.still -= 1;
                    layer.* = .none;
                },
                // Taken out of the list below.
                .restless => {
                    self.gone(allocator, row, box);
                    layer.* = .none;
                },
            }
        }
        self.touched.clearRetainingCapacity();
        self.anew = false;
        const settles = self.frame % settle_every == 0;
        var index: usize = 0;
        while (index < self.restless.items.len) {
            const row = self.restless.items[index];
            const layer = rows.items(.layer)[row];
            if (layer == .restless and !(settles and self.frame -% rows.items(.moved)[row] >= rest_frames)) {
                index += 1;
                continue;
            }
            _ = self.restless.swapRemove(index);
            if (layer == .restless) self.join(allocator, row, rows.items(.box)[row]);
            other = true;
        }
        if (other or before[0] != self.still or before[1] != self.restless.items.len) self.members += 1;
    }

    /// `row` is in the kept maps from now on.
    fn join(self: *Casters, allocator: Allocator, row: u32, box: culling.Box) void {
        self.rows.items(.layer)[row] = .still;
        self.still += 1;
        self.changes.note(allocator, box);
    }
};

test {
    _ = @import("shadow_casters_tests.zig");
}
