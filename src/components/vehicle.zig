//! **Vehicle** — wheels, tyres and an engine on a dynamic body
//! (docs/PHYSICS.md → "Vehicles").
//!
//! Put it on an entity that has a dynamic `RigidBody` and a `Collider` (the
//! chassis; a box a little shorter than the car, a mass of a car). The
//! wheels are rays with suspension, tyres, an engine, an automatic gearbox and
//! differentials — Jolt's `VehicleConstraint` in 3D; in 2D a wheel per axle on
//! Box2D's wheel joints (the side view of the same car). The car faces **−Z**
//! like everything else in the engine.
//!
//! **What it is** is `layout`: a `car` (four wheels at `±half_track` across and
//! at `front_axle` / `rear_axle` along it), a `motorcycle` (two in line; it
//! leans into a turn and stays up) or `tracked` (four road wheels a side that
//! turn together; it turns on the spot). Two or more rows in `wheels` say where
//! the wheels are instead, up to eight. `plan` is the one place that turns any
//! of it into a list of wheels and axles, for both engines and the debug draw.
//!
//! **The driver** is four numbers — `throttle` (−1 … 1; the gearbox reverses
//! on its own), `steering` (−1 left … 1 right), `brake` and `handbrake`
//! (0 … 1). By default the behaviour phase writes them from the input map
//! every frame (`throttle_action` = `Vertical`, `steer_action` = `Horizontal`,
//! `handbrake_action` = `jump`), so a car drives with no script at all; clear
//! an action's name and the number is the game's to set
//! (`self:set("Vehicle", { throttle = 1 })`).
//!
//! The four `wheel_front_left`-style fields (and each row's `entity`) name entities that DRAW the wheels: physics writes
//! each one's transform every step, spinning and steering, with the model's +Y
//! as the axle — a `cylinder` mesh is a wheel as it stands.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Entity = sparse_set.Entity;

/// Longest action name a field can hold (the input map's own limit).
pub const max_action_len: usize = 23;

/// Which wheels the engine turns.
pub const Drive = enum(u8) {
    front = 0,
    rear = 1,
    all = 2,
};

/// What kind of vehicle it is.
pub const Layout = enum(u8) {
    /// Steers with its wheels; as many as the rows say, four without any.
    car = 0,
    /// Two wheels in line. Leans towards the inside of a turn, up to
    /// `max_lean_deg`, and holds itself up.
    motorcycle = 1,
    /// The wheels on each side turn as one track; steering slows the inner
    /// track, and at a standstill turns the two against each other.
    tracked = 2,
};

/// Most wheels one vehicle can have.
pub const max_wheels: usize = 8;

/// One wheel of a vehicle that says where its own are.
pub const WheelRow = struct {
    /// Where its suspension is attached, metres from the entity: x across, y up
    /// and z along (the front is negative). The wheel hangs below it.
    position: math.Vec = .{ 0, 0, 0, 0 },
    /// Metres; 0 is the vehicle's `wheel_radius`.
    radius: f32 = 0,
    /// Its share of `max_steer_deg`: 1 steers as a front wheel does, 0 not at
    /// all, −1 the other way (a rear wheel that tightens the turn).
    steer: f32 = 0,
    /// Whether the engine turns it. Every driven axle gets an equal share.
    driven: bool = false,
    /// Whether the handbrake holds it.
    handbrake: bool = false,
    /// The entity that draws it, or none.
    entity: Entity = sparse_set.null_entity,
};

const wheel_fields = [_]FieldDescriptor{
    .{ .name = "position", .display_name = "Position", .field_type = .vec3, .speed = 0.01, .tooltip = "Where the top of its suspension is, in metres from the entity: x across, y up, z along (the front is negative)." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Metres; 0 uses the vehicle's Wheel Radius." },
    .{ .name = "steer", .display_name = "Steer", .field_type = .float, .min = -1.0, .max = 1.0, .speed = 0.01, .tooltip = "Share of Max Steer: 1 like a front wheel, 0 not at all, -1 the other way." },
    .{ .name = "driven", .display_name = "Driven", .field_type = .bool, .tooltip = "The engine turns it." },
    .{ .name = "handbrake", .display_name = "Handbrake", .field_type = .bool, .tooltip = "The handbrake holds it." },
    .{ .name = "entity", .display_name = "Drawn By", .field_type = .entity, .tooltip = "The entity that draws it (its +Y the axle); physics moves it every step." },
};

/// One wheel as physics builds it (`Vehicle.plan`).
pub const Wheel = struct {
    position: [3]f32 = .{ 0, 0, 0 },
    radius: f32 = 0.4,
    /// −1 … 1 of the vehicle's largest steering angle.
    steer: f32 = 0,
    driven: bool = false,
    handbrake: bool = false,
    entity: Entity = sparse_set.null_entity,
};

/// The wheels that share an axle: one or two indices into the plan's wheels.
pub const Axle = struct {
    left: ?u8 = null,
    right: ?u8 = null,
};

/// Every wheel of a vehicle and how they pair up.
pub const Plan = struct {
    wheel_list: [max_wheels]Wheel = @splat(.{}),
    wheel_total: u8 = 0,
    axle_list: [max_wheels]Axle = @splat(.{}),
    axle_total: u8 = 0,
    /// Whether the rows could not be used, and the layout's own wheels stand
    /// in for them.
    rows_ignored: bool = false,

    pub fn wheels(self: *const Plan) []const Wheel {
        return self.wheel_list[0..self.wheel_total];
    }

    pub fn axles(self: *const Plan) []const Axle {
        return self.axle_list[0..self.axle_total];
    }

    /// Whether the engine turns a wheel of this axle.
    pub fn drives(self: *const Plan, axle: Axle) bool {
        return self.anyOf(axle, "driven");
    }

    /// Whether the handbrake holds a wheel of this axle.
    pub fn holds(self: *const Plan, axle: Axle) bool {
        return self.anyOf(axle, "handbrake");
    }

    /// The one wheel an axle is in the 2D side view: where its first wheel is,
    /// the larger of the two radii, driven or held if either is.
    pub fn sideView(self: *const Plan, axle: Axle) Wheel {
        var wheel = self.wheel_list[axle.left orelse axle.right orelse 0];
        if (axle.right) |right| wheel.radius = @max(wheel.radius, self.wheel_list[right].radius);
        wheel.driven = self.drives(axle);
        wheel.handbrake = self.holds(axle);
        return wheel;
    }

    /// How many axles the engine turns.
    pub fn drivenAxles(self: *const Plan) u8 {
        var count: u8 = 0;
        for (self.axles()) |axle| count += @intFromBool(self.drives(axle));
        return count;
    }

    fn anyOf(self: *const Plan, axle: Axle, comptime field: []const u8) bool {
        for ([_]?u8{ axle.left, axle.right }) |index| {
            if (index) |at| if (@field(self.wheel_list[at], field)) return true;
        }
        return false;
    }

    fn add(self: *Plan, wheel: Wheel) void {
        if (self.wheel_total == max_wheels) return;
        self.wheel_list[self.wheel_total] = wheel;
        self.wheel_total += 1;
    }

    fn join(self: *Plan, axle: Axle) void {
        self.axle_list[self.axle_total] = axle;
        self.axle_total += 1;
    }

    /// Two wheels at one place along the vehicle, one on each side of its
    /// centre line, are an axle; any other wheel is one by itself. In the
    /// order the wheels come.
    fn pairUp(self: *Plan) void {
        self.axle_total = 0;
        for (self.wheels(), 0..) |wheel, at| {
            const index: u8 = @intCast(at);
            const left = wheel.position[0] < 0;
            const centre = @abs(wheel.position[0]) < same_place;
            if (!centre) {
                for (self.axle_list[0..self.axle_total]) |*axle| {
                    const other = axle.left orelse axle.right orelse continue;
                    const there = self.wheel_list[other].position;
                    if (@abs(there[2] - wheel.position[2]) > same_place or @abs(there[0]) < same_place) continue;
                    const side = if (left) &axle.left else &axle.right;
                    if (side.* != null) continue;
                    side.* = index;
                    break;
                } else self.join(if (left) .{ .left = index } else .{ .right = index });
            } else self.join(.{ .left = index });
        }
    }
};

/// Two wheels closer than this along the vehicle are on one axle, and one
/// closer than this to the centre line is on it, metres.
const same_place: f32 = 0.01;

/// Road wheels on each side of a `tracked` vehicle with no rows.
const track_wheels: usize = max_wheels / 2;

pub const Vehicle = struct {
    /// Wheel radius, metres.
    wheel_radius: f32 = 0.4,
    /// Wheel width, metres.
    wheel_width: f32 = 0.3,
    /// How far each wheel is from the centre line, metres.
    half_track: f32 = 0.9,
    /// Where the front axle is along the car, metres (forward is −Z).
    front_axle: f32 = -1.3,
    /// Where the rear axle is, metres.
    rear_axle: f32 = 1.3,
    /// Height of the suspension's top relative to the entity, metres.
    wheel_height: f32 = 0,
    /// Shortest the suspension gets (fully compressed), metres.
    suspension_min: f32 = 0.3,
    /// Longest it gets (hanging), metres.
    suspension_max: f32 = 0.5,
    /// Springiness of the suspension, hertz: 1.5 is a road car, 3 a racer.
    suspension_frequency: f32 = 1.5,
    /// How fast the suspension stops bouncing, 0 … 1.
    suspension_damping: f32 = 0.5,
    /// How far the front wheels turn, degrees.
    max_steer_deg: f32 = 30,
    /// The engine's torque, newton-metres.
    engine_torque: f32 = 500,
    /// Top engine speed, revolutions per minute.
    max_rpm: f32 = 6000,
    /// Which wheels the engine turns.
    drive: Drive = .rear,
    /// Brake torque per wheel at a full pedal, newton-metres.
    brake_torque: f32 = 1500,
    /// Handbrake torque on each rear wheel, newton-metres.
    handbrake_torque: f32 = 4000,
    /// Anti-roll-bar stiffness per axle, newtons per metre (0: none).
    anti_roll: f32 = 1000,
    /// The most the car may pitch or roll, degrees: it cannot flip past it.
    /// 180 turns the limit off.
    max_tilt_deg: f32 = 60,
    /// The accelerator: 1 forward, −1 backward (it brakes to a stop first).
    throttle: f32 = 0,
    /// The wheel: −1 full left, 1 full right.
    steering: f32 = 0,
    /// The brake pedal, 0 … 1.
    brake: f32 = 0,
    /// The handbrake, 0 … 1.
    handbrake: f32 = 0,
    /// The input-map action that writes `throttle` every frame ("" leaves it
    /// to the game).
    throttle_action: [max_action_len + 1]u8 = component_meta.fixedString(max_action_len + 1, "Vertical"),
    throttle_action_len: u8 = 8,
    /// The action that writes `steering`.
    steer_action: [max_action_len + 1]u8 = component_meta.fixedString(max_action_len + 1, "Horizontal"),
    steer_action_len: u8 = 10,
    /// The action that writes `brake`.
    brake_action: [max_action_len + 1]u8 = @splat(0),
    brake_action_len: u8 = 0,
    /// The action that writes `handbrake`.
    handbrake_action: [max_action_len + 1]u8 = component_meta.fixedString(max_action_len + 1, "jump"),
    handbrake_action_len: u8 = 4,
    /// The entity that draws the front-left wheel (none: no drawing).
    wheel_front_left: Entity = sparse_set.null_entity,
    /// The front-right wheel's.
    wheel_front_right: Entity = sparse_set.null_entity,
    /// The rear-left wheel's.
    wheel_rear_left: Entity = sparse_set.null_entity,
    /// The rear-right wheel's.
    wheel_rear_right: Entity = sparse_set.null_entity,
    /// Off parks it: no engine, no wheels, just the body.
    enabled: bool = true,
    /// What kind of vehicle it is.
    layout: Layout = .car,
    /// The most a `motorcycle` leans into a turn, degrees.
    max_lean_deg: f32 = 45,
    /// Where the wheels are, one row each: two to eight. Fewer is the layout's
    /// own wheels, from `half_track`, the axles and `wheel_height`.
    wheels: [max_wheels]WheelRow = @splat(.{}),
    wheel_count: u8 = 0,

    /// Runtime only (never serialised): forward speed after the last step,
    /// metres per second (negative backwards).
    speed: f32 = 0,
    /// Runtime only: the engine's revolutions per minute.
    rpm: f32 = 0,
    /// Runtime only: the gear it is in (negative is reverse).
    gear: i32 = 0,
    /// Runtime only: how many wheels touch the ground.
    wheels_down: u32 = 0,

    /// The action that writes `throttle` ("" when the game does).
    pub fn getThrottleAction(self: *const Vehicle) []const u8 {
        return self.throttle_action[0..self.throttle_action_len];
    }
    /// The action that writes `steering`.
    pub fn getSteerAction(self: *const Vehicle) []const u8 {
        return self.steer_action[0..self.steer_action_len];
    }
    /// The action that writes `brake`.
    pub fn getBrakeAction(self: *const Vehicle) []const u8 {
        return self.brake_action[0..self.brake_action_len];
    }
    /// The action that writes `handbrake`.
    pub fn getHandbrakeAction(self: *const Vehicle) []const u8 {
        return self.handbrake_action[0..self.handbrake_action_len];
    }

    /// The wheel-drawing entities, front-left, front-right, rear-left,
    /// rear-right — the order the physics side numbers the wheels.
    pub fn wheelEntities(self: *const Vehicle) [4]Entity {
        return .{ self.wheel_front_left, self.wheel_front_right, self.wheel_rear_left, self.wheel_rear_right };
    }

    /// **Every wheel it has and how they pair up**, from the rows when there
    /// are enough of them and from the layout's own measurements otherwise.
    /// Both engines build from this and the debug draw shows it, so they
    /// cannot disagree about where a wheel is.
    pub fn plan(self: *const Vehicle) Plan {
        var out = Plan{};
        const own = self.wheels[0..@min(self.wheel_count, max_wheels)];
        if (own.len >= 2 and (self.layout != .tracked or onBothSides(own))) {
            for (own) |row| out.add(.{
                .position = .{ row.position[0], row.position[1], row.position[2] },
                .radius = if (row.radius > 0) row.radius else self.wheel_radius,
                // A track is one thing: the engine, the brakes and the
                // steering take hold of all of it.
                .steer = if (self.layout == .tracked) 0 else std.math.clamp(row.steer, -1, 1),
                .driven = row.driven or self.layout == .tracked,
                .handbrake = row.handbrake or self.layout == .tracked,
                .entity = row.entity,
            });
            out.pairUp();
            return out;
        }
        out.rows_ignored = own.len > 0;

        const drawn = self.wheelEntities();
        const front = Wheel{ .radius = self.wheel_radius, .steer = 1, .driven = self.drive != .rear };
        const rear = Wheel{ .radius = self.wheel_radius, .driven = self.drive != .front, .handbrake = true };
        switch (self.layout) {
            .car => {
                for ([_]Wheel{ front, front, rear, rear }, drawn, 0..) |kind, entity, index| {
                    var wheel = kind;
                    const across = if (index % 2 == 0) -self.half_track else self.half_track;
                    wheel.position = .{ across, self.wheel_height, if (index < 2) self.front_axle else self.rear_axle };
                    wheel.entity = entity;
                    out.add(wheel);
                }
                // Said, not worked out: a car whose two axles are in one place
                // is still two axles.
                out.join(.{ .left = 0, .right = 1 });
                out.join(.{ .left = 2, .right = 3 });
            },
            .motorcycle => {
                for ([_]Wheel{ front, rear }, [_]f32{ self.front_axle, self.rear_axle }, [_]Entity{ drawn[0], drawn[2] }) |kind, along, entity| {
                    var wheel = kind;
                    wheel.position = .{ 0, self.wheel_height, along };
                    wheel.entity = entity;
                    out.add(wheel);
                }
                out.join(.{ .left = 0 });
                out.join(.{ .left = 1 });
            },
            .tracked => {
                // Front to rear, left then right at each place. The four
                // drawing entities take the corners.
                for (0..track_wheels) |place| {
                    const part = @as(f32, @floatFromInt(place)) / @as(f32, @floatFromInt(track_wheels - 1));
                    for ([_]f32{ -self.half_track, self.half_track }, 0..) |across, side| {
                        out.add(.{
                            .position = .{ across, self.wheel_height, self.front_axle + (self.rear_axle - self.front_axle) * part },
                            .radius = self.wheel_radius,
                            .driven = true,
                            .handbrake = true,
                            .entity = if (place == 0) drawn[side] else if (place == track_wheels - 1) drawn[2 + side] else sparse_set.null_entity,
                        });
                    }
                    const first: u8 = @intCast(place * 2);
                    out.join(.{ .left = first, .right = first + 1 });
                }
            },
        }
        return out;
    }

    fn onBothSides(own: []const WheelRow) bool {
        var left = false;
        var right = false;
        for (own) |row| {
            if (row.position[0] < 0) left = true else right = true;
        }
        return left and right;
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "wheel_radius", .display_name = "Wheel Radius", .field_type = .float, .min = 0.05, .max = 10.0, .speed = 0.01, .tooltip = "Wheel radius in metres." },
    .{ .name = "wheel_width", .display_name = "Wheel Width", .field_type = .float, .min = 0.01, .max = 10.0, .speed = 0.01, .tooltip = "Wheel width in metres." },
    .{ .name = "half_track", .display_name = "Half Track", .field_type = .float, .min = 0.0, .max = 20.0, .speed = 0.01, .tooltip = "How far each wheel is from the centre line, in metres." },
    .{ .name = "front_axle", .display_name = "Front Axle", .field_type = .float, .min = -50.0, .max = 50.0, .speed = 0.01, .tooltip = "Where the front wheels are along the car, in metres. Forward is -Z, so the front is negative." },
    .{ .name = "rear_axle", .display_name = "Rear Axle", .field_type = .float, .min = -50.0, .max = 50.0, .speed = 0.01, .tooltip = "Where the rear wheels are along the car, in metres." },
    .{ .name = "wheel_height", .display_name = "Wheel Height", .field_type = .float, .min = -20.0, .max = 20.0, .speed = 0.01, .tooltip = "Height of the top of the suspension relative to this entity, in metres." },
    .{ .name = "suspension_min", .display_name = "Suspension Min", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Shortest the suspension gets, fully compressed, in metres." },
    .{ .name = "suspension_max", .display_name = "Suspension Max", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Longest it gets, hanging free, in metres." },
    .{ .name = "suspension_frequency", .display_name = "Suspension Spring", .field_type = .float, .min = 0.1, .max = 20.0, .speed = 0.05, .tooltip = "Springiness in hertz: 1.5 is a road car, 3 a racer." },
    .{ .name = "suspension_damping", .display_name = "Suspension Damping", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "How fast the suspension stops bouncing, 0 to 1." },
    .{ .name = "max_steer_deg", .display_name = "Max Steer", .field_type = .float, .min = 0.0, .max = 89.0, .speed = 0.5, .tooltip = "How far the front wheels turn, in degrees." },
    .{ .name = "engine_torque", .display_name = "Engine Torque", .field_type = .float, .min = 0.0, .max = 1.0e6, .speed = 5.0, .tooltip = "The engine's torque in newton-metres." },
    .{ .name = "max_rpm", .display_name = "Max RPM", .field_type = .float, .min = 1000.0, .max = 30000.0, .speed = 50.0, .tooltip = "Top engine speed in revolutions per minute." },
    .{ .name = "drive", .display_name = "Drive", .field_type = .enum_field, .tooltip = "Which wheels the engine turns: front, rear or all." },
    .{ .name = "brake_torque", .display_name = "Brake Torque", .field_type = .float, .min = 0.0, .max = 1.0e6, .speed = 10.0, .tooltip = "Brake torque per wheel at a full pedal, in newton-metres." },
    .{ .name = "handbrake_torque", .display_name = "Handbrake Torque", .field_type = .float, .min = 0.0, .max = 1.0e6, .speed = 10.0, .tooltip = "Handbrake torque on each rear wheel, in newton-metres." },
    .{ .name = "anti_roll", .display_name = "Anti-Roll", .field_type = .float, .min = 0.0, .max = 1.0e6, .speed = 10.0, .tooltip = "Anti-roll-bar stiffness per axle in newtons per metre. 0 is none." },
    .{ .name = "max_tilt_deg", .display_name = "Max Tilt", .field_type = .float, .min = 1.0, .max = 180.0, .speed = 1.0, .tooltip = "The most the car may pitch or roll, in degrees: it cannot flip past it. 180 turns the limit off." },
    .{ .name = "throttle", .display_name = "Throttle", .field_type = .float, .min = -1.0, .max = 1.0, .speed = 0.01, .tooltip = "The accelerator: 1 forward, -1 backward. Written every frame from Throttle Action unless that is empty." },
    .{ .name = "steering", .display_name = "Steering", .field_type = .float, .min = -1.0, .max = 1.0, .speed = 0.01, .tooltip = "The wheel: -1 full left, 1 full right. Written from Steer Action unless that is empty." },
    .{ .name = "brake", .display_name = "Brake", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "The brake pedal, 0 to 1. Written from Brake Action unless that is empty." },
    .{ .name = "handbrake", .display_name = "Handbrake", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "The handbrake, 0 to 1. Written from Handbrake Action unless that is empty." },
    .{ .name = "throttle_action", .display_name = "Throttle Action", .field_type = .string, .len_field = "throttle_action_len", .tooltip = "The input-map action that drives Throttle. Empty leaves Throttle to a script." },
    .{ .name = "steer_action", .display_name = "Steer Action", .field_type = .string, .len_field = "steer_action_len", .tooltip = "The action that drives Steering." },
    .{ .name = "brake_action", .display_name = "Brake Action", .field_type = .string, .len_field = "brake_action_len", .tooltip = "The action that drives Brake." },
    .{ .name = "handbrake_action", .display_name = "Handbrake Action", .field_type = .string, .len_field = "handbrake_action_len", .tooltip = "The action that drives Handbrake." },
    .{ .name = "wheel_front_left", .display_name = "Front Left Wheel", .field_type = .entity, .tooltip = "An entity that draws the front-left wheel; physics moves it every step (its +Y is the axle)." },
    .{ .name = "wheel_front_right", .display_name = "Front Right Wheel", .field_type = .entity, .tooltip = "The entity that draws the front-right wheel." },
    .{ .name = "wheel_rear_left", .display_name = "Rear Left Wheel", .field_type = .entity, .tooltip = "The entity that draws the rear-left wheel." },
    .{ .name = "wheel_rear_right", .display_name = "Rear Right Wheel", .field_type = .entity, .tooltip = "The entity that draws the rear-right wheel." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off parks it: no engine and no wheels, just the body." },
    .{ .name = "layout", .display_name = "Layout", .field_type = .enum_field, .omit_default = true, .tooltip = "car steers with its wheels, motorcycle has two in line and leans into turns, tracked turns its left and right tracks (and turns on the spot)." },
    .{ .name = "max_lean_deg", .display_name = "Max Lean", .field_type = .float, .min = 0.0, .max = 80.0, .speed = 0.5, .omit_default = true, .tooltip = "The most a motorcycle leans into a turn, degrees." },
};

pub const rows = [_]RowsDescriptor{
    .{
        .name = "wheels",
        .display_name = "Wheels",
        .row_name = "Wheel",
        .count_field = "wheel_count",
        .omit_default = true,
        .fields = &wheel_fields,
        .tooltip = "Where the wheels are, two to eight of them. Empty: the layout's own (four for a car, two for a motorcycle, eight for tracks) from Half Track, the axles and Wheel Height.",
    },
};

pub const meta = component_meta.describeWithRows(Vehicle, .{
    .name = "Vehicle",
    .category = "Physics",
    .description = "A car (two to eight wheels), motorcycle or tracked vehicle on this dynamic body: suspension, tyres, engine, automatic gearbox; driven from the input map or by setting throttle and steering.",
    .also = "truck bike drive wheel",
}, &fields, &rows);

/// **The driver, from the input map.** Every action name that is not empty
/// writes its number; an empty one leaves the field to the game. Runs early in
/// the behaviour phase with the player's own controller, and the physics
/// `sync` of the NEXT frame hands the numbers to the car.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    _ = dt;
    if (ctx.input == null) return;
    for (ctx.world.entitiesWith(Vehicle)) |entity| {
        const car = ctx.world.getComponentMut(entity, Vehicle) orelse continue;
        if (!car.enabled) continue;
        if (car.throttle_action_len != 0) car.throttle = std.math.clamp(ctx.actionValueFor(entity, car.getThrottleAction()), -1, 1);
        if (car.steer_action_len != 0) car.steering = std.math.clamp(ctx.actionValueFor(entity, car.getSteerAction()), -1, 1);
        if (car.brake_action_len != 0) car.brake = std.math.clamp(@abs(ctx.actionValueFor(entity, car.getBrakeAction())), 0, 1);
        if (car.handbrake_action_len != 0) car.handbrake = std.math.clamp(@abs(ctx.actionValueFor(entity, car.getHandbrakeAction())), 0, 1);
    }
}

test {
    std.testing.refAllDecls(@This());
}
