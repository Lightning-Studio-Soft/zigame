//! **What one player's actions remember from one stepped frame to the next**
//! (docs/PROJECT_FORMAT.md -> "Tap, hold and the others", "Contexts"): how long
//! a button has been down, the first of two taps, how far into a combo, which
//! chord is held, and what was already down when its context came on.
//!
//! It counts stepped frames and nothing else, so the same presses are the same
//! actions on every machine. In a network match it runs where a player's own
//! frames are read (`input_ops.captureInputPages`): the frame that is sent
//! already says "dodged", never "tapped Shift".
//!
//! A map with none of this never comes here (`ActionMap.remembers`): it is
//! `ActionMap.apply`, as it always was.
const std = @import("std");
const action_map = @import("action_map.zig");
const action_context = @import("action_context.zig");
const action_extras = @import("action_extras.zig");
const input = @import("../scripting/input.zig");

const Action = action_map.Action;
const ActionMap = action_map.ActionMap;
const Binding = action_map.Binding;
const InputSnapshot = input.InputSnapshot;

/// Fixed steps a second (`Session.fixed_dt`).
pub const steps_a_second: f32 = 60;

/// How far an axis action is pushed to count as a combo's press.
const pushed: f32 = 0.5;

/// What one action remembers.
const Row = struct {
    /// Its bindings that are down, a bit each, whether or not it counts.
    raw: u16 = 0,
    /// Its chords that are held.
    chords: u16 = 0,
    /// Bindings that count again only once they are let go: held from before
    /// the context came on, or the last key of a chord.
    wait: u16 = 0,
    /// Bindings a higher context has, and those that did not count before the
    /// contexts last changed (every one of an action that was off).
    taken: u16 = 0,
    was_taken_or_off: u16 = 0,
    /// Whether it counted at all (its context was on).
    on: bool = false,
    /// A button was down, before the trigger had its say.
    pressed: bool = false,
    /// The action is down, and the other way for an axis pushed to its end.
    down: bool = false,
    other: bool = false,
    was_down: bool = false,
    was_other: bool = false,
    /// The trigger's: a toggle that is on, a second tap or a combo still held.
    lit: bool = false,
    /// The player's own "press once instead of holding" (`Action.toggled`).
    kept: bool = false,
    kept_from: bool = false,
    /// Frames down, or since the last press.
    frames: u32 = 0,
    /// The taps so far, or the combo's next step.
    step: u8 = 0,
};

/// One input of one binding, to find who else wants it.
const Claim = struct {
    name: u64,
    priority: i32,
    action: u32,
    binding: u8,

    fn before(_: void, a: Claim, b: Claim) bool {
        if (a.name != b.name) return a.name < b.name;
        return a.priority > b.priority;
    }
};

/// The last key of a chord that is held, and how many inputs the chord has.
const Held = struct { name: u64, size: u8 };
const max_held: usize = 8;

pub const Memory = struct {
    allocator: ?std.mem.Allocator = null,
    rows: []Row = &.{},
    claims: []Claim = &.{},
    /// The contexts that counted at the last frame.
    on: action_context.Set = 0,
    /// Nothing is remembered yet: what is held now was not held before anything.
    fresh: bool = true,
    /// The player changed what a button does, and what they held then is
    /// still held (`rebind`).
    holds: bool = false,
    /// Other inputs are behind the actions since the last frame (`turn`), so
    /// whose they are is settled again.
    turned: bool = false,

    pub fn deinit(self: *Memory) void {
        if (self.allocator) |allocator| {
            allocator.free(self.rows);
            allocator.free(self.claims);
        }
        self.* = .{};
    }

    /// Begin again, at Stop, at a scene load and when the map changes.
    pub fn forget(self: *Memory) void {
        self.fresh = true;
        self.holds = false;
        self.turned = false;
        self.on = 0;
    }

    /// **The player gave something another input.** What they hold right now
    /// is no press of what it does from here on: the K just picked for the
    /// jump has to be let go before it jumps. Used by a map that remembers
    /// nothing else too, for as long as `holds` says.
    pub fn rebind(self: *Memory) void {
        self.forget();
        self.holds = true;
    }

    /// **The same buttons are other actions now**: a controller held in one
    /// hand turned to its other half (`runtime/one_hand.zig`). What an action is
    /// doing goes on, and so does a button that is its in both; one that is
    /// down and was somebody else's waits to be let go. `used` is whether this
    /// memory had the last frame, `snapshot` what is down now.
    pub fn turn(self: *Memory, allocator: std.mem.Allocator, from: *const ActionMap, to: *const ActionMap, snapshot: *const InputSnapshot, used: bool) void {
        if (!used) self.forget();
        const first = self.fresh;
        if (from.count != to.count) return self.rebind();
        self.fit(allocator, to) catch return self.rebind();
        for (from.slice(), to.slice(), self.rows) |*old, *new, *row| {
            const was = row.*;
            if (first) row.on = true;
            row.raw = 0;
            row.chords = 0;
            row.wait = 0;
            row.taken = 0;
            for (new.slice(), 0..) |*binding, index| {
                const mark = action_map.bindingBit(index);
                const place = for (old.slice(), 0..) |*other, at| {
                    if (other.source == binding.source and other.sign == binding.sign and std.ascii.eqlIgnoreCase(other.getName(), binding.getName())) break at;
                } else {
                    // A stick goes on where it is.
                    if (new.kind == .digital or binding.source != .axis) row.wait |= mark;
                    continue;
                };
                const before = action_map.bindingBit(place);
                if (if (first) isDown(new, binding, snapshot) else was.raw & before != 0) row.raw |= mark;
                if (was.chords & before != 0) row.chords |= mark;
                if (was.wait & before != 0) row.wait |= mark;
            }
        }
        self.fresh = false;
        self.turned = true;
        self.holds = true;
    }

    /// Whether the contexts at the last frame had action `index` of the map.
    pub fn isOn(self: *const Memory, index: usize) bool {
        return self.fresh or index >= self.rows.len or self.rows[index].on;
    }

    /// Room for `map`'s actions, all forgotten when it is another number of them.
    fn fit(self: *Memory, allocator: std.mem.Allocator, map: *const ActionMap) error{OutOfMemory}!void {
        var bindings: usize = 0;
        if (map.contexts.count != 0) for (map.slice()) |*action| {
            bindings += action.binding_count;
        };
        if (self.rows.len != map.count) {
            const holds = self.holds;
            self.deinit();
            self.holds = holds;
            self.rows = try allocator.alloc(Row, map.count);
            self.allocator = allocator;
        }
        // Another number of inputs behind the same actions forgets nothing.
        if (self.claims.len != bindings) {
            const claims = try allocator.alloc(Claim, bindings);
            allocator.free(self.claims);
            self.claims = claims;
        }
        if (self.fresh) @memset(self.rows, .{});
    }

    /// **Every action's value into `snapshot`**, for a map that remembers:
    /// what `ActionMap.apply` is for the others. `asked` is the contexts the
    /// game has on for this player and `menu_up` whether a screen has the
    /// input. Once a stepped frame.
    pub fn apply(self: *Memory, allocator: std.mem.Allocator, map: *const ActionMap, snapshot: *InputSnapshot, asked: action_context.Set, menu_up: bool) void {
        // With no memory to be had the buttons still press what they are bound to.
        self.fit(allocator, map) catch return map.apply(snapshot);
        const on = map.contexts.settle(asked, menu_up);
        const changed = self.fresh or self.turned or on != self.on;
        self.turned = false;
        var held: [max_held]Held = undefined;
        const chords = self.readInputs(map, snapshot, on, changed, &held);
        var place: usize = 0;
        for (map.slice(), self.rows) |*action, *row| {
            if (action.kind == .digital and action.trigger == .combo and row.on) continue;
            applyOne(map, action, row, snapshot, &place, chords, menu_up and !reachesMenus(map, action));
        }
        for (map.slice(), self.rows) |*action, *row| {
            if (action.kind != .digital or action.trigger != .combo or !row.on) continue;
            const down = kept(action, row, self.combo(map, action, row), menu_up and !reachesMenus(map, action));
            note(row, down, false);
            snapshot.setNextAction(&place, action.getName(), down) catch {};
        }
        self.on = on;
        self.fresh = false;
        if (self.holds) self.holds = for (self.rows) |*row| {
            if (row.wait != 0) break true;
        } else false;
    }

    /// What is down now, whose it is, and which chords are held (answered:
    /// their last keys, in `held`).
    fn readInputs(self: *Memory, map: *const ActionMap, snapshot: *const InputSnapshot, on: action_context.Set, changed: bool, held: *[max_held]Held) []const Held {
        if (changed) self.divide(map, on);
        var count: usize = 0;
        for (map.slice(), self.rows) |*action, *row| {
            // Read for an action whose context is off too: what is held as it
            // comes on is not a press.
            const before = if (self.fresh) heldBefore(action, snapshot, self.holds) else row.raw;
            row.raw = 0;
            for (action.slice(), 0..) |*binding, index| {
                if (isDown(action, binding, snapshot)) row.raw |= action_map.bindingBit(index);
            }
            if (!row.on) continue;
            row.wait &= row.raw;
            // What was down already as its context comes on, or as the one
            // above lets go of it, waits to be let go: the E that got into the
            // car does not get out of it. A stick goes on, and so does an axis
            // on keys. Nor does what is held through a scene load begin a
            // hold, a tap or a toggle of the next one.
            if (changed and (action.kind == .digital or self.holds and self.fresh)) row.wait |= row.raw & before & self.gained(action, row);
            for (action.slice(), 0..) |*binding, index| {
                if (!binding.isChord()) continue;
                const mark = action_map.bindingBit(index);
                // It begins with the last key pressed while the others are
                // held, and lasts while all of them are.
                const begins = row.chords & mark != 0 or before & mark == 0 or self.fresh;
                const whole = row.raw & mark != 0 and begins and binding.heldDown(snapshot);
                if (!whole) {
                    row.chords &= ~mark;
                    continue;
                }
                row.chords |= mark;
                if (row.taken & mark == 0 and count < held.len) {
                    held[count] = .{ .name = hashOf(binding.main()), .size = binding.cut_count + 1 };
                    count += 1;
                }
            }
        }
        return held[0..count];
    }

    /// The bindings of `row` that did not count at the last frame and do now.
    fn gained(self: *const Memory, action: *const Action, row: *const Row) u16 {
        if (self.fresh) return if (action.trigger == .press and !self.holds) 0 else std.math.maxInt(u16);
        return row.was_taken_or_off & ~row.taken;
    }

    /// Which actions count with `on` on, and which of their inputs a higher
    /// context has.
    fn divide(self: *Memory, map: *const ActionMap, on: action_context.Set) void {
        var count: usize = 0;
        for (map.slice(), self.rows, 0..) |*action, *row, index| {
            const counts = action.contexts == 0 or action.contexts & on != 0;
            row.was_taken_or_off = if (row.on) row.taken else std.math.maxInt(u16);
            if (!counts or !row.on) row.* = .{ .raw = row.raw, .was_taken_or_off = row.was_taken_or_off };
            row.on = counts;
            row.taken = 0;
            // A menu's own buttons are never anybody else's.
            if (!counts or self.claims.len == 0 or action_map.isMenuAction(action.getName())) continue;
            const priority = map.contexts.priorityOf(action.contexts, on);
            for (action.slice(), 0..) |*binding, place| {
                self.claims[count] = .{ .name = hashOf(binding.getName()), .priority = priority, .action = @intCast(index), .binding = @intCast(place) };
                count += 1;
            }
        }
        const claims = self.claims[0..count];
        std.mem.sort(Claim, claims, {}, Claim.before);
        var highest: ?Claim = null;
        for (claims) |claim| {
            if (highest == null or highest.?.name != claim.name) highest = claim;
            if (claim.priority < highest.?.priority) self.rows[claim.action].taken |= action_map.bindingBit(claim.binding);
        }
    }

    /// **What action `index` is doing, in words**, for whoever wants to know
    /// why a hold or a combo does not come: "down", "held 0.20 of 0.30 s",
    /// "one tap, 0.12 s left for the second", "step 2 of 3 done, 0.40 s left",
    /// "pressed, but a higher context has that button". An axis is its value.
    /// Nothing for one at rest.
    pub fn tell(self: *const Memory, map: *const ActionMap, index: usize, snapshot: *const InputSnapshot, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const action = &map.slice()[index];
        const name = action.getName();
        if (action.kind == .axis) {
            const value = snapshot.axis(name);
            if (value != 0) return writer.print("{d:.2}", .{value});
        } else if (snapshot.actionDown(name)) return writer.writeAll("down");
        if (index >= self.rows.len) return;
        const row = &self.rows[index];
        const held = row.raw != 0;
        if (held and !row.on) return writer.writeAll("pressed, but none of its contexts is on");
        if (held and row.raw & ~row.taken == 0) return writer.writeAll("pressed, but a higher context has that button");
        if (held and row.raw & ~(row.taken | row.wait) == 0) return writer.writeAll("pressed since before it counted: let go first");
        if (action.kind == .axis or !row.on) return;
        const time = framesOf(map, action.time());
        switch (action.trigger) {
            .press, .toggle, .repeat => {},
            .tap => if (held) {
                if (row.frames > time) return writer.print("held longer than a tap ({d:.2} s)", .{secondsOf(time)});
                try writer.print("pressed; a tap when it is let go within {d:.2} s", .{secondsOf(time -| row.frames)});
            },
            .hold => if (held) try writer.print("held {d:.2} of {d:.2} s", .{ secondsOf(row.frames), secondsOf(time) }),
            .double_tap => if (row.step == 1 and row.frames <= time) try writer.print("one tap, {d:.2} s left for the second", .{secondsOf(time - row.frames)}),
            .combo => {
                if (row.step == 0 or row.frames > time) return;
                var steps = action_extras.comboSteps(action);
                var count: usize = 0;
                while (steps.next()) |_| count += 1;
                try writer.print("step {d} of {d} done, {d:.2} s left for the next", .{ row.step, count, secondsOf(time - row.frames) });
            },
        }
    }

    /// Whether a combo is down: its last action was pressed in time, and is
    /// still held.
    fn combo(self: *const Memory, map: *const ActionMap, action: *const Action, row: *Row) bool {
        row.frames +|= 1;
        var steps = action_extras.comboSteps(action);
        var first: []const u8 = "";
        var next: []const u8 = "";
        var last: []const u8 = "";
        var count: u8 = 0;
        while (steps.next()) |step| : (count += 1) {
            if (count == 0) first = step;
            if (count == row.step) next = step;
            last = step;
        }
        if (row.lit) {
            if (self.stepIs(map, last, .held)) return true;
            row.lit = false;
        }
        if (row.step != 0 and row.frames > framesOf(map, action.time())) {
            row.step = 0;
            next = first;
        }
        if (self.stepIs(map, next, .pressed)) {
            row.step += 1;
            row.frames = 0;
        } else if (row.step != 0 and self.stepIs(map, first, .pressed)) {
            row.step = 1;
            row.frames = 0;
        }
        if (count == 0 or row.step < count) return false;
        row.step = 0;
        row.lit = true;
        return true;
    }

    /// Whether a combo's step ("down", "down+right", "-Horizontal") was
    /// pressed this frame, or is held.
    fn stepIs(self: *const Memory, map: *const ActionMap, step: []const u8, what: enum { pressed, held }) bool {
        var names = std.mem.tokenizeScalar(u8, step, '+');
        var fresh = false;
        var any = false;
        while (names.next()) |text| {
            const written = std.mem.trim(u8, text, " ");
            const back = written.len > 1 and written[0] == '-';
            const name = if (back) written[1..] else written;
            const index = for (map.slice(), 0..) |*action, place| {
                if (std.ascii.eqlIgnoreCase(action.getName(), name)) break place;
            } else return false;
            // A combo of combos would depend on their order.
            if (map.slice()[index].trigger == .combo) return false;
            const row = &self.rows[index];
            const down = if (back) row.other else row.down;
            const was = if (back) row.was_other else row.was_down;
            if (!down) return false;
            if (!was) fresh = true;
            any = true;
        }
        return any and (what == .held or fresh);
    }
};

/// Whether an action is still read while a screen has the input: a menu's own,
/// and those of a `menus` context.
fn reachesMenus(map: *const ActionMap, action: *const Action) bool {
    return action_map.isMenuAction(action.getName()) or map.contexts.isForMenus(action.contexts);
}

/// One action that is no combo: its buttons, its trigger, its value. `place` is
/// where the last one's was (`InputSnapshot.setNextAction`), and `behind`
/// whether a menu has it now: what one press keeps down is up there, is not
/// turned by a press, and is down again when the menu goes.
fn applyOne(map: *const ActionMap, action: *const Action, row: *Row, snapshot: *InputSnapshot, place: *usize, held: []const Held, behind: bool) void {
    const name = action.getName();
    if (name.len == 0) return;
    if (!row.on) {
        switch (action.kind) {
            .digital => snapshot.setNextAction(place, name, false) catch {},
            .axis => snapshot.setAxis(name, 0) catch {},
        }
        return;
    }
    var skip = row.taken | row.wait;
    for (action.slice(), 0..) |*binding, index| {
        const mark = action_map.bindingBit(index);
        if (binding.isChord() and row.chords & mark == 0) skip |= mark;
        // The longest chord wins: Ctrl+S is not also S, not even once Ctrl is
        // let go first.
        if (held.len != 0 and row.raw & mark != 0 and longer(held, binding)) {
            skip |= mark;
            if (action.kind == .digital) row.wait |= mark;
        }
    }
    if (action.kind == .axis) skip |= map.restingBits(action, snapshot);
    const value = action.valueBut(snapshot, skip);
    if (action.kind == .axis) {
        note(row, value > pushed, value < -pushed);
        snapshot.setAxis(name, value) catch {};
        return;
    }
    const down = kept(action, row, fires(map, action, row, value != 0, behind), behind);
    note(row, down, false);
    snapshot.setNextAction(place, name, down) catch {};
}

/// Whether a chord of more inputs than `binding` is held on the same last key.
fn longer(held: []const Held, binding: *const Binding) bool {
    const name = hashOf(binding.main());
    for (held) |chord| {
        if (chord.name == name and chord.size > binding.cut_count + 1) return true;
    }
    return false;
}

/// Whether the action is down, now that a button behind it is or is not.
fn fires(map: *const ActionMap, action: *const Action, row: *Row, pressed: bool, behind: bool) bool {
    const was = row.pressed;
    row.pressed = pressed;
    const begins = pressed and !was;
    const time = framesOf(map, action.time());
    switch (action.trigger) {
        .press, .combo => return pressed,
        .toggle => {
            if (begins and !behind) row.lit = !row.lit;
            return row.lit and !behind;
        },
        // The two are each other's opposite: the same button with the same
        // time is a tap or a hold, never both and never neither.
        .tap => {
            const tapped = was and !pressed and row.frames <= time;
            row.frames = if (pressed) (if (begins) 1 else row.frames +| 1) else 0;
            return tapped;
        },
        .hold => {
            row.frames = if (pressed) (if (begins) 1 else row.frames +| 1) else 0;
            return row.frames > time;
        },
        .double_tap => {
            row.frames +|= 1;
            if (begins) {
                row.lit = row.step == 1 and row.frames <= time;
                row.step = if (row.lit) 0 else 1;
                row.frames = 0;
            }
            if (!pressed) row.lit = false;
            return row.lit;
        },
        .repeat => {
            if (!pressed) return false;
            row.frames = if (begins) 0 else row.frames +| 1;
            if (begins) return true;
            const delay = @max(2, framesOf(map, if (action.delay > 0) action.delay else action_map.default_delay));
            // Two frames at least: a press has to be let go to be pressed again.
            return row.frames >= delay and (row.frames - delay) % @max(2, time) == 0;
        },
    }
}

/// The player's own "press once, then again to let go" on top of the trigger.
fn kept(action: *const Action, row: *Row, down: bool, behind: bool) bool {
    if (!action.toggled) return down;
    if (down and !row.kept_from and !behind) row.kept = !row.kept;
    row.kept_from = down;
    return row.kept and !behind;
}

fn note(row: *Row, down: bool, other: bool) void {
    row.was_down = row.down;
    row.was_other = row.other;
    row.down = down;
    row.other = other;
}

/// Whether a binding's own input is down: a chord's last, a stick past the
/// action's dead zone in the binding's direction.
fn isDown(action: *const Action, binding: *const Binding, snapshot: *const InputSnapshot) bool {
    if (binding.source != .axis) return snapshot.isDown(binding.main());
    const sign: f32 = @floatFromInt(binding.sign);
    return snapshot.axis(binding.main()) * sign > @max(action.dead_zone, 1e-4);
}

/// The buttons of `action` that were down before this frame, for a memory
/// that has seen none: held through a scene load. A stick or a trigger says
/// nothing of it, so whether they count is the caller's (`sticks`).
fn heldBefore(action: *const Action, snapshot: *const InputSnapshot, sticks: bool) u16 {
    var before: u16 = 0;
    for (action.slice(), 0..) |*binding, index| {
        if (binding.source == .axis) {
            if (sticks) before |= action_map.bindingBit(index);
            continue;
        }
        if (snapshot.isDown(binding.main()) and !snapshot.pressed(binding.main())) before |= action_map.bindingBit(index);
    }
    return before;
}

/// `seconds` in stepped frames, as long as the player's timing makes them.
fn framesOf(map: *const ActionMap, seconds: f32) u32 {
    const timing = if (map.timing > 0) @min(map.timing, max_timing) else 1;
    const frames = @round(seconds * steps_a_second * timing);
    return @intFromFloat(std.math.clamp(frames, 1, action_map.max_seconds * steps_a_second * max_timing));
}

fn secondsOf(frames: u32) f32 {
    return @as(f32, @floatFromInt(frames)) / steps_a_second;
}

/// The slowest timing a player may ask for.
pub const max_timing: f32 = 4;

/// A name of an input, whatever its letters' case.
fn hashOf(name: []const u8) u64 {
    var lower: [action_map.max_binding_len]u8 = undefined;
    const text = std.ascii.lowerString(&lower, name[0..@min(name.len, lower.len)]);
    return std.hash.Wyhash.hash(0, text);
}

test {
    _ = @import("action_memory_tests.zig");
}
