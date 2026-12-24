//! **Characters with a body, in a saved simulation** (docs/PHYSICS.md →
//! "Saving and restoring the simulation"): what `jolt_skeletons.zig` keeps
//! beside Jolt's own bytes, written and read back in the world's saved state:
//! how one lies, how a push rocks it, what hangs loose of it, and the pushes it
//! got that the next step takes. A character that
//! fell, got up or had a limb let go since the save is another body set, and a
//! restore refuses it as it refuses any other.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const body_plan = @import("body_plan.zig");
const glue = @import("jolt_glue.zig");
const jolt_skeletons = @import("jolt_skeletons.zig");
const jolt_world = @import("jolt_world.zig");
const state_mod = @import("state.zig");

const Entity = world_mod.Entity;
const JoltWorld = jolt_world.JoltWorld;
const Reader = state_mod.Reader;
const Record = jolt_skeletons.Record;
const Writer = state_mod.Writer;
const max_parts = body_plan.max_parts;

/// Every character, by entity.
pub fn save(self: *JoltWorld, out: *Writer) error{OutOfMemory}!void {
    const table = &self.skeletons;
    const entities = try state_mod.sortedKeys(*Record, self.allocator, &table.records);
    defer self.allocator.free(entities);
    try out.word(@intCast(entities.len));
    for (entities) |entity| {
        const record = table.records.get(entity).?;
        try out.word(entity);
        try out.byte(@backingInt(record.mode));
        try out.byte(record.count);
        for (record.parts[0..record.count]) |part| try out.word(@backingInt(part.id));
        try writeFrame(out, record.frame);
        try writeStanding(out, record);
        try out.byte(record.push_count);
        for (record.pushes[0..record.push_count]) |push| try writePush(out, push);
        if (record.mode == .animated) continue;
        for (record.places[0..record.entry.plan.count]) |place| try writePlace(out, place);
        try out.word(record.clip orelse std.math.maxInt(u32));
        try out.float(record.clip_seconds);
        try out.float(record.blend);
        try out.float(record.still);
        try out.float(record.calm);
        try out.vec3(record.pelvis_speed);
        try writeFrame(out, record.stood);
        try writeTurn(out, record.carrier_turn);
        try out.vec3(record.carrier_reach);
        try out.float(record.feet);
        try out.vec3(record.offset);
        try out.vec3(record.written);
        try out.boolean(record.began);
        try out.boolean(record.asked);
        try out.byte(record.retry);
        try out.float(record.lain);
        try out.word(record.wide.mask);
        for (record.ranges[0..record.entry.plan.count]) |range| {
            for ([_]f32{ range.bend, range.side, range.twist[0], range.twist[1] }) |angle| try out.float(angle);
        }
        for (record.apart[0..record.entry.plan.count]) |parts| try out.word(parts.mask);
    }

    const pairs = try self.allocator.alloc(u64, table.touches.count());
    defer self.allocator.free(pairs);
    var keys = table.touches.keyIterator();
    var count: usize = 0;
    while (keys.next()) |key| : (count += 1) pairs[count] = key.*;
    std.mem.sort(u64, pairs, {}, std.sort.asc(u64));
    try out.word(@intCast(pairs.len));
    for (pairs) |pair| {
        try out.long(pair);
        try out.word(@bitCast(table.touches.get(pair).?));
    }

    try out.byte(table.early_count);
    for (table.early[0..table.early_count]) |early| {
        try out.word(early.entity);
        try writePush(out, .{ .part = early.part, .impulse = early.impulse, .point = early.point });
    }
}

/// Read what `save` wrote. Without `apply` it only says whether these are the
/// characters and the bodies there are now; with it, everything is put back.
pub fn restore(self: *JoltWorld, in: *Reader, apply: bool) state_mod.Error!void {
    const table = &self.skeletons;
    const count = try in.word();
    if (count != table.records.count()) return error.StateMismatch;
    for (0..count) |_| {
        const record = table.records.get(try in.word()) orelse return error.StateMismatch;
        const mode = try in.byte();
        if (mode > @backingInt(jolt_skeletons.Mode.standing)) return error.StateCorrupt;
        if (try in.byte() != record.count) return error.StateMismatch;
        for (record.parts[0..record.count]) |part| {
            if (try in.word() != @backingInt(part.id)) return error.StateMismatch;
        }
        var held = record.*;
        held.mode = @fromBackingInt(mode);
        held.frame = try readFrame(in);
        try readStanding(in, &held);
        held.push_count = try in.byte();
        if (held.push_count > jolt_skeletons.max_pushes) return error.StateCorrupt;
        for (held.pushes[0..held.push_count]) |*push| {
            push.* = try readPush(in);
            if (push.part >= record.entry.plan.count) return error.StateCorrupt;
        }
        if (held.mode != .animated) try readRest(in, &held);
        if (!apply) continue;
        record.* = held;
        record.posed = null;
        if (record.count > 0) meetAsBefore(self, record);
    }
    const pairs = try in.word();
    if (apply) table.touches.clearRetainingCapacity();
    for (0..pairs) |_| {
        const pair = try in.long();
        const touching = try in.word();
        if (apply) table.touches.put(self.allocator, pair, @bitCast(touching)) catch {};
    }

    const early = try in.byte();
    if (early > jolt_skeletons.max_pushes) return error.StateCorrupt;
    if (apply) table.early_count = early;
    for (0..early) |index| {
        const entity = try in.word();
        const push = try readPush(in);
        if (apply) table.early[index] = .{ .entity = entity, .part = push.part, .impulse = push.impulse, .point = push.point };
    }
}

fn writePush(out: *Writer, push: jolt_skeletons.Push) error{OutOfMemory}!void {
    try out.byte(push.part);
    try out.vec3(push.impulse);
    try out.boolean(push.point != null);
    if (push.point) |point| try out.vec3(point);
}

fn readPush(in: *Reader) state_mod.Error!jolt_skeletons.Push {
    return .{ .part = try in.byte(), .impulse = try in.vec3(), .point = if (try in.boolean()) try in.vec3() else null };
}

/// What of `Record`'s "Standing" is there: most characters have none of it.
const has_rock: u8 = 1;
const has_shove: u8 = 2;
const has_loose: u8 = 4;
const has_looks: u8 = 8;
const has_strength: u8 = 16;

fn writeStanding(out: *Writer, record: *const Record) error{OutOfMemory}!void {
    const rock = &record.rock;
    const loose = &record.loose;
    const shoved = @reduce(.Or, record.shove != math.vec3_zero);
    const hangs = loose.named != 0 or loose.any();
    var has: u8 = 0;
    if (rock.any()) has |= has_rock;
    if (shoved) has |= has_shove;
    if (hangs) has |= has_loose;
    if (record.looks > 0) has |= has_looks;
    if (record.mode == .standing) has |= has_strength;
    try out.byte(has);
    try out.byte(record.heard);
    try out.byte(record.crowded);
    try out.boolean(record.held_down);
    if (rock.any()) {
        try out.word(rock.swinging.mask);
        try out.float(rock.since);
        var parts = rock.swinging.iterator(.{});
        while (parts.next()) |index| {
            try out.vec3(rock.turned[index]);
            try out.vec3(rock.speed[index]);
        }
    }
    if (shoved) try out.vec3(record.shove);
    if (hangs) {
        try out.word(loose.wanted.mask);
        try out.word(loose.fading.mask);
        try out.word(record.free.mask);
        try out.float(loose.since);
        try out.long(loose.named);
        try out.boolean(loose.made);
        for (loose.share[0..record.entry.plan.count]) |share| try out.float(share);
    }
    if (record.looks > 0) {
        try out.byte(record.looks);
        for (record.drawn[0..record.entry.plan.count]) |place| try writePlace(out, place);
        for (record.earlier[0..record.entry.plan.count]) |place| try writePlace(out, place);
    }
    if (record.mode == .standing) {
        const standing = &record.standing;
        for (standing.clips[0..record.entry.plan.count]) |place| try writePlace(out, place);
        for (standing.went.middle[0..record.entry.plan.count]) |speed| try out.vec3(speed);
        for (standing.went.spin[0..record.entry.plan.count]) |spin| try out.vec3(spin);
        for ([_]math.Vec{ standing.stood, standing.going, standing.leans }) |value| try out.vec3(value);
        try out.float(standing.gone);
    }
}

fn readStanding(in: *Reader, record: *Record) state_mod.Error!void {
    const has = try in.byte();
    record.heard = try in.byte();
    record.crowded = try in.byte();
    record.held_down = try in.boolean();
    record.rock = .{};
    record.shove = math.vec3_zero;
    record.loose = .{};
    record.looks = 0;
    if (has & has_rock != 0) {
        record.rock.swinging.mask = try in.word();
        record.rock.since = try in.float();
        var parts = record.rock.swinging.iterator(.{});
        while (parts.next()) |index| {
            record.rock.turned[index] = try in.vec3();
            record.rock.speed[index] = try in.vec3();
        }
    }
    if (has & has_shove != 0) record.shove = try in.vec3();
    if (has & has_loose != 0) {
        const loose = &record.loose;
        loose.wanted.mask = try in.word();
        loose.fading.mask = try in.word();
        const free = try in.word();
        if (record.count > 0 and free != record.free.mask) return error.StateMismatch;
        loose.since = try in.float();
        loose.named = try in.long();
        loose.made = try in.boolean();
        for (loose.share[0..record.entry.plan.count]) |*share| share.* = try in.float();
    }
    if (has & has_looks != 0) {
        record.looks = try in.byte();
        if (record.looks > 2) return error.StateCorrupt;
        for (record.drawn[0..record.entry.plan.count]) |*place| place.* = try readPlace(in);
        for (record.earlier[0..record.entry.plan.count]) |*place| place.* = try readPlace(in);
    }
    if (has & has_strength != 0) {
        // What pulls it is one of the simulation's own, which is as it was.
        const standing = &record.standing;
        for (standing.clips[0..record.entry.plan.count]) |*place| place.* = try readPlace(in);
        for (standing.went.middle[0..record.entry.plan.count]) |*speed| speed.* = try in.vec3();
        for (standing.went.spin[0..record.entry.plan.count]) |*spin| spin.* = try in.vec3();
        for ([_]*math.Vec{ &standing.stood, &standing.going, &standing.leans }) |value| value.* = try in.vec3();
        standing.gone = try in.float();
    }
}

fn readRest(in: *Reader, record: *Record) state_mod.Error!void {
    const parts = record.entry.plan.count;
    for (record.places[0..parts]) |*place| place.* = try readPlace(in);
    const clip = try in.word();
    record.clip = if (clip == std.math.maxInt(u32)) null else clip;
    record.clip_seconds = try in.float();
    record.blend = try in.float();
    record.still = try in.float();
    record.calm = try in.float();
    record.pelvis_speed = try in.vec3();
    record.stood = try readFrame(in);
    record.carrier_turn = try readTurn(in);
    record.carrier_reach = try in.vec3();
    record.feet = try in.float();
    record.offset = try in.vec3();
    record.written = try in.vec3();
    record.began = try in.boolean();
    record.asked = try in.boolean();
    record.retry = try in.byte();
    record.lain = try in.float();
    record.wide.mask = try in.word();
    for (record.ranges[0..parts]) |*range| {
        range.bend = try in.float();
        range.side = try in.float();
        range.twist = .{ try in.float(), try in.float() };
    }
    for (record.apart[0..parts]) |*others| others.mask = try in.word();
}

/// Which parts pass through each other and how far each joint bends are not in
/// Jolt's own bytes.
fn meetAsBefore(self: *JoltWorld, record: *Record) void {
    const plan = &record.entry.plan;
    const group = record.group orelse return;
    const meets = if (record.mode == .standing) record.loose.wanted else plan.every();
    for (0..plan.count) |index| {
        for (0..index) |other| {
            const through = plan.through[index].isSet(other) or record.apart[index].isSet(other) or !(meets.isSet(index) or meets.isSet(other));
            glue.JPC_ZG_PartGroup_SetCollide(group, @intCast(index), @intCast(other), !through);
        }
        jolt_skeletons.setRange(record, index);
    }
    if (record.mode != .limp) return;
    const world = self.skeletons.world orelse return;
    const ragdoll = world.getComponent(record.entity, components.Ragdoll) orelse return;
    jolt_skeletons.setCalm(record, ragdoll.stiffness);
}

fn writePlace(out: *Writer, place: body_plan.Place) error{OutOfMemory}!void {
    try out.vec3(place.at);
    try writeTurn(out, place.turn);
}

fn readPlace(in: *Reader) state_mod.Error!body_plan.Place {
    return .{ .at = try in.vec3(), .turn = try readTurn(in) };
}

fn writeFrame(out: *Writer, frame: body_plan.Frame) error{OutOfMemory}!void {
    try out.vec3(frame.at);
    try writeTurn(out, frame.turn);
    try out.float(frame.scale);
}

fn readFrame(in: *Reader) state_mod.Error!body_plan.Frame {
    return .{ .at = try in.vec3(), .turn = try readTurn(in), .scale = try in.float() };
}

fn writeTurn(out: *Writer, turn: math.Quat) error{OutOfMemory}!void {
    const lanes: [4]f32 = turn;
    for (lanes) |lane| try out.float(lane);
}

fn readTurn(in: *Reader) state_mod.Error!math.Quat {
    var lanes: [4]f32 = undefined;
    for (&lanes) |*lane| lane.* = try in.float();
    return lanes;
}
