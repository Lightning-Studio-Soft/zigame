//! **Where a shot puts the camera** (docs/STORY.md → "Cameras"): a `Shot` of a
//! time line or a talk, the moment, and where everybody stands, turned into a
//! place, a direction and a lens.
//!
//! A shot says what the picture is OF, and the rig finds the camera: keep one,
//! two or more actors in frame at a size film people have words for, look over
//! somebody's shoulder, ride on something, travel through points, or be the
//! player's own camera. It is a function of the shot, the time and the poses,
//! with nothing remembered, so the same moment is the same picture scrubbed or
//! played. Fitting uses the shape of the picture the time line asks for (its
//! bars, else what every window shows of it), never the window's: a wide window
//! shows more at the sides, a tall one more above and below (`film_lens.zig`),
//! and neither moves anybody.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");
const ease_mod = @import("ease.zig");
const sway_mod = @import("sway.zig");
const camera_path = @import("camera_path.zig");
const film_lens = @import("film_lens.zig");
const file_mod = @import("timeline_file.zig");

const Vec = math.Vec;
pub const Shot = file_mod.Shot;
pub const Size = file_mod.Size;

/// What the camera sees with.
pub const View = struct {
    position: [3]f32 = .{ 0, 0, 0 },
    /// Local −Z looks forward, as every camera's does.
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
    /// Degrees, top to bottom.
    fov: f32 = default_fov,
    /// Metres to what is sharp; only read while `blur` is above 0.
    focus: f32 = 10,
    /// How blurred the rest is, 0 for not at all.
    blur: f32 = 0,
    /// Half the height of what a flat camera sees, metres; 0 for a deep one.
    flat: f32 = 0,
    /// The shape of the picture that is seen whole in any window, and how far
    /// that holds: 0 on the player's own camera (`film_lens.zig`).
    shape: f32 = default_shape,
    film: f32 = 1,
    /// The camera whose look (`PostProcess`) it has, or nobody's in particular.
    look: u32 = no_look,
    /// What of its place (metres, in the world) and of its turn is the hand that
    /// holds it or a shake: a player who asked for less is shown less of it.
    swing: [3]f32 = .{ 0, 0, 0 },
    lean: [4]f32 = .{ 0, 0, 0, 1 },
};

/// Degrees of view of a shot that does not say and frames nobody.
pub const default_fov: f32 = 45;
/// The shape of the picture when a time line has no bars, and the part of it
/// that is seen in any window: whom a shot is about is kept in that.
pub const default_aspect: f32 = 16.0 / 9.0;
pub const default_shape: f32 = film_lens.least_shape;
const no_look: u32 = @import("../ecs/world.zig").null_entity;
/// How tall somebody is taken for when nothing says.
pub const default_height: f32 = 1.8;
/// The camera never comes nearer to an actor than this, metres.
const nearest: f32 = 0.35;

/// Somebody, or something, a shot is about.
pub const Body = struct {
    position: [3]f32,
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
    /// The height of its lowest point above the world's 0, and how tall it is.
    feet: f32,
    height: f32,
    /// A character has a face; a thing is looked at in the middle.
    character: bool = false,
    /// The way its face or its front is; −Z of `rotation` when left out.
    front: ?[3]f32 = null,
    /// Where a character's face is as it sits, crouches or stands, when its model
    /// says so.
    face: ?Face = null,

    fn heightAt(self: Body, share: f32) f32 {
        return self.feet + self.height * share;
    }

    /// Where its eyes are, or its middle.
    pub fn eyes(self: Body) Vec {
        if (self.face) |face| return vecOf(face.eyes);
        return math.vec3(self.position[0], self.heightAt(if (self.character) eye_share else 0.5), self.position[2]);
    }

    /// What a shot that looks at it looks at: under the chin, or its middle.
    pub fn target(self: Body) Vec {
        const chin = 0.82;
        if (self.face) |face| return vecOf(face.eyes) - math.vec3(0, (eye_share - chin) * self.height, 0);
        return math.vec3(self.position[0], self.heightAt(if (self.character) chin else 0.5), self.position[2]);
    }

    /// The level way it faces.
    fn facing(self: Body) Vec {
        const forward = if (self.front) |front| vecOf(front) else zm.rotate(zm.loadArr4(self.rotation), math.vec3_forward);
        return level(forward) orelse math.vec3_forward;
    }
};

/// A character's face, in the world.
pub const Face = struct {
    /// Between the eyes.
    eyes: [3]f32,
    /// Metres from them to the top of the head, hair and hat too.
    crown: f32,
};

/// Eyes are at this share of the height of a person who stands.
const eye_share: f32 = 0.93;

/// What a shot may ask about the world: the session's, or a test's.
pub const Stage = struct {
    ctx: *const anyopaque,
    /// Who or what `name` is, or null when nobody is called that.
    body: *const fn (ctx: *const anyopaque, name: []const u8) ?Body,
    /// What the camera of `name` sees; `Shot.game_camera` is the player's.
    camera: *const fn (ctx: *const anyopaque, name: []const u8) ?View,
    /// Metres from `from` towards `to` where a wall is in the way, or null.
    wall: ?*const fn (ctx: *const anyopaque, from: [3]f32, to: [3]f32) ?f32 = null,
    /// Where a place the file gives is now, when the world may have left the
    /// numbers its scene was written in (a floating origin).
    here: ?*const fn (ctx: *const anyopaque, place: [3]f32) [3]f32 = null,
    /// Width by height of the picture, and of the part every window shows.
    aspect: f32 = default_aspect,
    shape: f32 = default_shape,
};

/// The view of one shot at `time` (seconds of the time line), before any
/// glide. `seed` sets the hand that holds it apart from the other shots'.
pub fn view(shot: *const Shot, time: f64, stage: Stage, seed: u32) View {
    const seconds = shot.seconds orelse 0;
    const gone = if (seconds > 0) (time - shot.at) / seconds else 1;
    const progress: f32 = @floatCast(ease_mod.apply(shot.travel, gone));

    var out: View = .{};
    if (shot.camera.len > 0) {
        out = stage.camera(stage.ctx, shot.camera) orelse .{};
        if (!shot.isGame()) out.film = 1;
    } else if (flatCamera(stage)) |own| {
        out = flatPicture(shot, progress, own, stage);
    } else if (shot.frame.len > 0) {
        out = framed(shot, stage);
    } else {
        out = placed(shot, progress, stage);
    }
    if (shot.fov) |fov| out.fov = fov;
    if (shot.fov_end) |end| out.fov += (end - out.fov) * progress;
    const near = shot.zoom orelse 1;
    zoom(&out, near + ((shot.zoom_end orelse near) - near) * progress);
    if (shot.roll != 0) out.rotation = turnBy(out.rotation, .{ 0, 0, shot.roll });
    focusOn(&out, shot, stage);
    out.shape = stage.shape;
    return swayed(out, sway_mod.handheld(time, shot.handheld, seed));
}

/// Show `times` as little: everything in the picture is that much larger.
fn zoom(out: *View, times: f32) void {
    if (times == 1 or !(times > 0)) return;
    if (out.flat > 0) out.flat /= times else out.fov = math.toDegrees(2 * std.math.atan(halfTangent(out.fov) / times));
}

/// The player's camera when it is a flat one.
fn flatCamera(stage: Stage) ?View {
    const own = stage.camera(stage.ctx, Shot.game_camera) orelse return null;
    return if (own.flat > 0) own else null;
}

/// A shot of a flat camera. It is turned as the player's is, or as the shot
/// says, and slides: what the shot is about is in the middle, and what it frames
/// says how much is seen. Looking at something from the side is not for it.
fn flatPicture(shot: *const Shot, progress: f32, own: View, stage: Stage) View {
    var out: View = .{ .position = own.position, .rotation = own.rotation, .fov = own.fov, .flat = own.flat };
    if (shot.rotation) |degrees| out.rotation = euler.quatFromDegrees(degrees);
    const turn = zm.loadArr4(out.rotation);
    var middle: ?Vec = null;
    const ridden = if (shot.on.len > 0) stage.body(stage.ctx, shot.on) else null;
    if (shot.frame.len > 0) {
        middle = flatFrame(shot, turn, stage, &out.flat);
    } else if (shot.points.len > 0) {
        middle = seated(camera_path.at(shot.points, progress).position, ridden, stage);
    } else if (lookTarget(shot, stage)) |goal| {
        middle = goal;
    } else if (shot.position) |position| {
        middle = seated(vecOf(position), ridden, stage);
    } else if (ridden) |body| {
        middle = body.target();
    }
    if (middle) |place| out.position = arrayOf(slid(vecOf(own.position), place, rotated(turn, math.vec3_forward)));
    return out;
}

/// A place the shot gives: from `ridden`, or one of the scene's.
fn seated(place: Vec, ridden: ?Body, stage: Stage) Vec {
    const body = ridden orelse return here(place, stage);
    return rotated(zm.loadArr4(body.rotation), place) + vecOf(body.position);
}

/// Where a place of the scene, as its file has it, is now.
fn here(place: Vec, stage: Stage) Vec {
    const find = stage.here orelse return place;
    return vecOf(find(stage.ctx, arrayOf(place)));
}

/// Where a flat camera that was at `from` stands to have `place` in the middle:
/// as deep in the scene as it was, or, looking down, as high above it.
fn slid(from: Vec, place: Vec, forward: Vec) Vec {
    const down = -forward[1];
    const away = if (down > 0.1) @max((from[1] - place[1]) / down, 1) else math.dot3(place - from, forward)[0];
    return place - forward * math.splat3(away);
}

/// The middle of the actors in the frame, and in `flat` how much has to be seen
/// to have all of them in it; null when nobody is there.
fn flatFrame(shot: *const Shot, turn: zm.Quat, stage: Stage, flat: *f32) ?Vec {
    const right = rotated(turn, math.vec3(1, 0, 0));
    const up = rotated(turn, math.vec3_up);
    var low = math.vec3(std.math.inf(f32), std.math.inf(f32), 0);
    var high = -low;
    var depth: f32 = 0;
    var count: usize = 0;
    for (shot.frame[0..@min(shot.frame.len, max_framed)]) |name| {
        const body = stage.body(stage.ctx, name) orelse continue;
        const framing = framingOf(shot.size, body.character);
        const beside = body.height * framing.beside;
        const feet = math.vec3(body.position[0], body.heightAt(framing.low), body.position[2]);
        const head = math.vec3(body.position[0], body.heightAt(framing.high), body.position[2]);
        for ([2]Vec{ feet, head }) |end| {
            const across = math.dot3(end, right)[0];
            low[0] = @min(low[0], across - beside);
            high[0] = @max(high[0], across + beside);
            // From above somebody is as long as they are wide.
            const along = math.dot3(end, up)[0];
            const least = beside * (1 - @abs(up[1]));
            low[1] = @min(low[1], along - least);
            high[1] = @max(high[1], along + least);
        }
        depth += math.dot3(feet, math.cross3(up, right))[0];
        count += 1;
    }
    if (count == 0) return null;
    // Of somebody who shows nothing there is no size: as much as the player sees.
    const wanted = @max((high[1] - low[1]) * 0.5, (high[0] - low[0]) * 0.5 / stage.shape);
    if (wanted > 0.01) flat.* = wanted;
    const middle = (low + high) * math.splat3(0.5);
    const forward = math.cross3(up, right);
    return right * math.splat3(middle[0]) + up * math.splat3(middle[1] + shot.height) + forward * math.splat3(depth / @as(f32, @floatFromInt(count)));
}

/// A place the shot gives, and what it looks at from there.
fn placed(shot: *const Shot, progress: f32, stage: Stage) View {
    const ridden = if (shot.on.len > 0) stage.body(stage.ctx, shot.on) else null;
    var spot: camera_path.Spot = .{ .position = math.vec3_zero, .direction = math.vec3_zero };
    if (shot.points.len > 0) {
        spot = camera_path.at(shot.points, progress);
        spot.position = seated(spot.position, ridden, stage);
    } else if (shot.position) |position| {
        spot.position = seated(vecOf(position), ridden, stage);
    } else if (ridden) |body| {
        spot.position = vecOf(body.position);
    } else if (stage.camera(stage.ctx, Shot.game_camera)) |game| {
        // Nowhere to stand: where the player's camera is.
        spot.position = vecOf(game.position);
        if (!hasLook(shot)) return game;
    }
    var out: View = .{};
    if (ridden) |body| {
        out.rotation = body.rotation;
        // A camera on a car's bonnet that a wall comes between is worse than
        // one a little nearer.
        if (stage.wall) |wall| spot.position = clearOf(stage, wall, vecOf(body.position), spot.position);
    } else if (lookAlong(spot.direction)) |along| {
        out.rotation = along;
    }
    out.position = arrayOf(spot.position);
    if (lookTarget(shot, stage)) |goal| {
        if (lookAlong(goal - spot.position)) |toward| out.rotation = toward;
    } else if (shot.rotation) |degrees| {
        const turn = euler.quatFromDegrees(degrees);
        out.rotation = if (ridden != null) arrayOf4(math.qmul(zm.loadArr4(turn), zm.loadArr4(out.rotation))) else turn;
    }
    return out;
}

fn hasLook(shot: *const Shot) bool {
    return shot.look_at.len > 0 or shot.look_point != null or shot.rotation != null;
}

/// What the shot looks at, when it names something.
fn lookTarget(shot: *const Shot, stage: Stage) ?Vec {
    const offset = vecOf(shot.look_offset);
    if (shot.look_at.len > 0) {
        if (stage.body(stage.ctx, shot.look_at)) |body| return body.target() + offset;
    }
    if (shot.look_point) |place| return here(vecOf(place), stage) + offset;
    return null;
}

/// How a size is framed: the part of an actor it shows, from the feet (0) to
/// the top of the head (1), the room beside each in heights, and its lens.
const Framing = struct {
    low: f32,
    high: f32,
    beside: f32,
    fov: f32,
    rise: f32 = 0,
    /// It is of the face and what is under it, wherever that is, and not of
    /// somebody from the ground up.
    from_eyes: bool = false,
    /// The least room over the top of the head, in heights: hair is not cut off.
    over: ?f32 = null,

    /// What it shows of one actor: over which spot, from how low to how high.
    const Part = struct { spot: Vec, low: f32, high: f32 };

    fn of(self: Framing, body: Body) Part {
        const face = (if (self.from_eyes) body.face else null) orelse
            return .{ .spot = vecOf(body.position), .low = body.heightAt(self.low), .high = body.heightAt(self.high) };
        const least = if (self.over) |room| face.crown + room * body.height else 0;
        return .{
            .spot = vecOf(face.eyes),
            .low = face.eyes[1] + (self.low - eye_share) * body.height,
            .high = face.eyes[1] + @max((self.high - eye_share) * body.height, least),
        };
    }
};

fn framingOf(size: Size, character: bool) Framing {
    if (!character) return switch (size) {
        .detail => .{ .low = 0.3, .high = 0.7, .beside = 0.2, .fov = 28 },
        .close => .{ .low = 0.05, .high = 0.95, .beside = 0.45, .fov = 32 },
        .medium => .{ .low = -0.2, .high = 1.2, .beside = 0.7, .fov = 38 },
        .full => .{ .low = -0.4, .high = 1.5, .beside = 0.95, .fov = 42, .rise = 0.3 },
        .wide => .{ .low = -1.5, .high = 3, .beside = 2.2, .fov = 50, .rise = 1 },
    };
    return switch (size) {
        .detail => .{ .low = 0.81, .high = 1.05, .beside = 0.10, .fov = 24, .from_eyes = true },
        .close => .{ .low = 0.66, .high = 1.10, .beside = 0.17, .fov = 28, .from_eyes = true, .over = 0.03 },
        .medium => .{ .low = 0.42, .high = 1.14, .beside = 0.26, .fov = 34, .from_eyes = true, .over = 0.05 },
        .full => .{ .low = -0.10, .high = 1.16, .beside = 0.36, .fov = 40 },
        .wide => .{ .low = -0.8, .high = 2.0, .beside = 1.3, .fov = 50, .rise = 0.7 },
    };
}

/// Most actors one shot keeps in the picture.
pub const max_framed: usize = 8;

/// The camera that keeps the actors of `shot.frame` in the picture.
fn framed(shot: *const Shot, stage: Stage) View {
    var bodies: [max_framed]Body = undefined;
    var count: usize = 0;
    for (shot.frame[0..@min(shot.frame.len, max_framed)]) |name| {
        bodies[count] = stage.body(stage.ctx, name) orelse continue;
        count += 1;
    }
    // Nobody is there: the picture stays the player's.
    if (count == 0) return stage.camera(stage.ctx, Shot.game_camera) orelse .{};
    const actors = bodies[0..count];
    if (shot.over.len > 0) {
        if (stage.body(stage.ctx, shot.over)) |near| return overShoulder(shot, near, actors, stage);
    }
    const framing = framingOf(shot.size, actors[0].character);
    const fov = shot.fov orelse framing.fov;

    // The way round them the camera stands, level: from one actor's own
    // facing, or from the line that joins the first two.
    var from = actors[0].facing();
    var side: f32 = 35;
    if (count > 1) {
        side = 90;
        if (level(vecOf(actors[1].position) - vecOf(actors[0].position))) |line| from = line;
    }
    const outward = turnedAbout(from, shot.side orelse side);

    var middle = math.vec3_zero;
    var eye_height: f32 = 0;
    var low: f32 = std.math.inf(f32);
    var high: f32 = -std.math.inf(f32);
    var tallest: f32 = 0;
    for (actors) |body| {
        const part = framing.of(body);
        middle += part.spot;
        eye_height += body.eyes()[1];
        low = @min(low, part.low);
        high = @max(high, part.high);
        tallest = @max(tallest, body.height);
    }
    const share = 1 / @as(f32, @floatFromInt(count));
    middle *= math.splat3(share);
    eye_height *= share;
    middle[1] = (low + high) * 0.5;
    const stands = eye_height + shot.height + framing.rise * tallest;

    // The distance is what the tilt needs and the tilt is what the distance
    // gives: three rounds settle both to a millimetre, always the same three.
    var tilt = Tilt.of(outward, 0);
    var distance: f32 = 4;
    var across: f32 = 0;
    for (0..3) |_| {
        const fit = fitActors(actors, framing, middle, tilt, fov, stage.shape);
        distance = @max(fit.distance, nearest + tallest * 0.2);
        across = fit.across;
        tilt = Tilt.of(outward, std.math.clamp((stands - middle[1]) / distance, -0.95, 0.95));
    }
    var aim = middle + tilt.right * math.splat3(across);
    if (count == 1 and actors[0].character) {
        // Room in front of a face: somebody who looks left stands to the right.
        const room = math.dot3(actors[0].facing(), tilt.right)[0] * (high - low) * 0.22;
        aim += tilt.right * math.splat3(room);
    }
    var position = aim - tilt.forward * math.splat3(distance);
    if (stage.wall) |wall| position = clearOf(stage, wall, aim, position);
    return .{ .position = arrayOf(position), .rotation = lookAlong(aim - position) orelse tilt.rotation(), .fov = fov };
}

/// Which way a camera looks: level round, and up or down.
const Tilt = struct {
    forward: Vec,
    right: Vec,
    up: Vec,

    /// Looking back along `outward`, down by the sine `down`.
    fn of(outward: Vec, down: f32) Tilt {
        const flat = @sqrt(1 - down * down);
        const forward = -outward * math.splat3(flat) + math.vec3(0, -down, 0);
        const right = math.normalize3(math.cross3(forward, math.vec3_up));
        return .{ .forward = forward, .right = right, .up = math.cross3(right, forward) };
    }

    fn rotation(self: Tilt) [4]f32 {
        return lookAlong(self.forward) orelse .{ 0, 0, 0, 1 };
    }
};

/// How far back the camera stands to have every actor in the picture, and how
/// far to the side of `middle` it aims so they are in the middle of it.
fn fitActors(actors: []const Body, framing: Framing, middle: Vec, tilt: Tilt, fov: f32, aspect: f32) struct { distance: f32, across: f32 } {
    const half_height = halfTangent(fov);
    const half_width = half_height * aspect;
    var leftmost: f32 = std.math.inf(f32);
    var rightmost: f32 = -std.math.inf(f32);
    for (actors) |body| {
        const beside = body.height * framing.beside;
        const across = math.dot3(framing.of(body).spot - middle, tilt.right)[0];
        leftmost = @min(leftmost, across - beside);
        rightmost = @max(rightmost, across + beside);
    }
    const centre = (leftmost + rightmost) * 0.5;
    var distance: f32 = 0;
    for (actors) |body| {
        const beside = body.height * framing.beside;
        const part = framing.of(body);
        for ([2]f32{ part.low, part.high }) |height| {
            const corner = math.vec3(part.spot[0], height, part.spot[2]) - middle;
            const depth = math.dot3(corner, tilt.forward)[0];
            const across = @abs(math.dot3(corner, tilt.right)[0] - centre) + beside;
            const along = @abs(math.dot3(corner, tilt.up)[0]);
            distance = @max(distance, @max(across / half_width, along / half_height) - depth);
        }
    }
    return .{ .distance = distance, .across = centre };
}

/// Behind `near`'s shoulder, looking at the actors.
fn overShoulder(shot: *const Shot, near: Body, actors: []const Body, stage: Stage) View {
    var goal = math.vec3_zero;
    for (actors) |body| goal += body.eyes();
    goal /= math.splat3(@floatFromInt(actors.len));
    const eyes = near.eyes();
    const toward = level(goal - eyes) orelse near.facing();
    // The right shoulder, or the left for a `side` below 0.
    const hand: f32 = if ((shot.side orelse 1) < 0) -1 else 1;
    const right = math.cross3(toward, math.vec3_up) * math.splat3(hand);
    const scale = near.height / default_height;
    const position_wanted = eyes - toward * math.splat3(0.95 * scale) + right * math.splat3(0.46 * scale) +
        math.vec3(0, 0.08 * scale + shot.height, 0);
    const position = if (stage.wall) |wall| clearOf(stage, wall, eyes, position_wanted) else position_wanted;
    const away = @max(math.length3(goal - position)[0], 0.5);
    // The lens is chosen for the size asked for, from where the camera has to be.
    const framing = framingOf(shot.size, actors[0].character);
    const shows = (framing.high - framing.low) * actors[0].height;
    const fov = shot.fov orelse std.math.clamp(math.toDegrees(2 * std.math.atan(shows * 0.5 / away)), 14, 50);
    // The shoulder takes one side of the picture; whom it is about gets the other.
    const width = away * halfTangent(fov) * stage.aspect;
    const chest = math.vec3(0, (((framing.low + framing.high) * 0.5) - eye_share) * actors[0].height * 0.6, 0);
    const aim = goal + chest - right * math.splat3(width * 0.30);
    return .{ .position = arrayOf(position), .rotation = lookAlong(aim - position) orelse .{ 0, 0, 0, 1 }, .fov = fov };
}

/// `wanted`, or in front of the wall that stands between it and `from`.
fn clearOf(stage: Stage, wall: *const fn (*const anyopaque, [3]f32, [3]f32) ?f32, from: Vec, wanted: Vec) Vec {
    const hit = wall(stage.ctx, arrayOf(from), arrayOf(wanted)) orelse return wanted;
    const away = math.length3(wanted - from)[0];
    if (away < 1e-4 or hit >= away) return wanted;
    const kept = @max(hit - 0.2, @min(away, 0.15));
    return from + (wanted - from) * math.splat3(kept / away);
}

/// Focus the lens the way the shot asks.
fn focusOn(out: *View, shot: *const Shot, stage: Stage) void {
    var metres = shot.focus_distance;
    if (shot.focus.len > 0) {
        if (stage.body(stage.ctx, shot.focus)) |body| {
            const sharp = if (body.character) body.eyes() else body.target();
            metres = @max(math.dot3(sharp - vecOf(out.position), forwardOf(out.*))[0], 0.05);
        }
    }
    const sharp = metres orelse return;
    out.focus = sharp;
    out.blur = shot.blur;
}

/// Between two views, `amount` (0 to 1) of the way. At 1 it IS the second, to
/// the last bit: what gives the camera back to the player without a jump.
pub fn blend(from: View, to: View, amount: f32) View {
    if (amount <= 0) return from;
    if (amount >= 1) return to;
    var out: View = .{};
    for (&out.position, from.position, to.position) |*lane, start, end| lane.* = start + (end - start) * amount;
    out.rotation = between(from.rotation, to.rotation, amount);
    out.fov = from.fov + (to.fov - from.fov) * amount;
    // What is sharp stays sharp while the camera leaves it or comes to it: only a
    // lens that blurs has something to keep, so between two of them it travels.
    const start_focus = sharpFrom(out, if (from.blur > 0) from else to);
    const end_focus = sharpFrom(out, if (to.blur > 0) to else from);
    out.focus = start_focus + (end_focus - start_focus) * amount;
    out.blur = from.blur + (to.blur - from.blur) * amount;
    // Flat and deep have nothing between them: the glide is all of the second's kind.
    out.flat = if (from.flat > 0 and to.flat > 0) from.flat + (to.flat - from.flat) * amount else to.flat;
    out.film = from.film + (to.film - from.film) * amount;
    out.shape = if (to.film > 0) to.shape else from.shape;
    out.look = if (amount < 0.5) from.look else to.look;
    for (&out.swing, from.swing, to.swing) |*lane, start, end| lane.* = start + (end - start) * amount;
    out.lean = between(from.lean, to.lean, amount);
    return out;
}

/// Metres from where `seen` stands to what `lens` has sharp.
fn sharpFrom(seen: View, lens: View) f32 {
    const place = vecOf(lens.position) + forwardOf(lens) * math.splat3(lens.focus);
    const away = place - vecOf(seen.position);
    // Straight ahead is what counts. What it has turned its back on is still as
    // far as it is, not at the tip of the lens.
    return @max(math.dot3(away, forwardOf(seen))[0], math.length3(away)[0] * 0.5, 0.05);
}

/// Between two rotations, the short way round.
pub fn between(from: [4]f32, to: [4]f32, amount: f32) [4]f32 {
    const mixed = zm.slerp(zm.loadArr4(from), zm.loadArr4(to), amount);
    const size = zm.length4(mixed)[0];
    if (!(size > 1e-6)) return to;
    return arrayOf4(mixed / math.splat(size));
}

/// `view` moved and turned by `sway`, along and about its own axes.
pub fn swayed(from: View, sway: sway_mod.Sway) View {
    var out = from;
    const turn = zm.loadArr4(from.rotation);
    var shift = sway.shift;
    var turned = sway.turn;
    if (from.flat > 0) {
        // A flat picture that is turned up or round only leans: what the turn
        // would do to a deep one is a slide.
        const metres = from.flat / (default_fov * 0.5);
        shift = .{ -turned[1] * metres, turned[0] * metres, 0 };
        turned = .{ 0, 0, turned[2] };
    }
    for (&out.position, &out.swing, arrayOf(zm.rotate(turn, vecOf(shift)))) |*lane, *swing, metres| {
        lane.* += metres;
        swing.* += metres;
    }
    out.rotation = turnBy(from.rotation, turned);
    out.lean = turnBy(from.lean, turned);
    return out;
}

/// `rotation`, turned about its own right, up and back by a few degrees.
fn turnBy(rotation: [4]f32, degrees: [3]f32) [4]f32 {
    if (degrees[0] == 0 and degrees[1] == 0 and degrees[2] == 0) return rotation;
    return arrayOf4(math.qmul(zm.loadArr4(euler.quatFromDegrees(degrees)), zm.loadArr4(rotation)));
}

/// The rotation that looks along `direction` with up staying up; null when
/// there is no direction.
pub fn lookAlong(direction: Vec) ?[4]f32 {
    const across = @sqrt(direction[0] * direction[0] + direction[2] * direction[2]);
    if (across < 1e-5 and @abs(direction[1]) < 1e-5) return null;
    // Straight up or down there is no way round to read.
    const yaw = if (across < 1e-5) 0 else std.math.atan2(-direction[0], -direction[2]);
    const pitch = std.math.atan2(direction[1], across);
    const turn = math.quatFromAxisAngle(math.vec3_up, yaw);
    const tilt = math.quatFromAxisAngle(math.vec3_right, pitch);
    return arrayOf4(math.qmul(tilt, turn));
}

/// `direction` with its height taken out, one metre long; null when it is upright.
fn level(direction: Vec) ?Vec {
    const across = @sqrt(direction[0] * direction[0] + direction[2] * direction[2]);
    if (across < 1e-4) return null;
    return math.vec3(direction[0] / across, 0, direction[2] / across);
}

/// A level direction turned about up: 90 degrees is to its left.
fn turnedAbout(direction: Vec, degrees: f32) Vec {
    const turn = zm.sincos(math.toRadians(degrees));
    return math.vec3(direction[0] * turn[1] + direction[2] * turn[0], 0, direction[2] * turn[1] - direction[0] * turn[0]);
}

/// The tangent of half of `degrees`, from the engine's own sine.
fn halfTangent(degrees: f32) f32 {
    const turn = zm.sincos(math.toRadians(degrees * 0.5));
    return turn[0] / turn[1];
}

fn rotated(turn: zm.Quat, vector: Vec) Vec {
    return zm.rotate(turn, vector);
}

fn forwardOf(seen: View) Vec {
    return zm.rotate(zm.loadArr4(seen.rotation), math.vec3_forward);
}

fn vecOf(lanes: [3]f32) Vec {
    return math.vec3(lanes[0], lanes[1], lanes[2]);
}

fn arrayOf(vector: Vec) [3]f32 {
    return .{ vector[0], vector[1], vector[2] };
}

fn arrayOf4(vector: Vec) [4]f32 {
    return .{ vector[0], vector[1], vector[2], vector[3] };
}

test {
    _ = @import("camera_rig_tests.zig");
}
