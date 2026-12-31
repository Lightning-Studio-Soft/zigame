/// Light interface — runtime-polymorphic light trait.
///
/// Any type can be a light by implementing `toGpu(*const T) GpuLight`.
/// Use `Light.vtableFor(T)` to auto-generate the vtable, or provide a custom one.
const math = @import("../../math/vec.zig");

pub const Vec = math.Vec;

pub const LightKind = enum(u32) {
    directional = 0,
    point = 1,
    spot = 2,
};

/// GPU-uploadable light data. Padded to 64 bytes for uniform array alignment.
pub const GpuLight = extern struct {
    // direction xyz + kind in w
    dir_x: f32 = 0,
    dir_y: f32 = 0,
    dir_z: f32 = 0,
    dir_w: f32 = 0,
    // color xyz + intensity in w
    col_r: f32 = 1,
    col_g: f32 = 1,
    col_b: f32 = 1,
    col_w: f32 = 0,
    // position xyz + range in w
    pos_x: f32 = 0,
    pos_y: f32 = 0,
    pos_z: f32 = 0,
    pos_w: f32 = 0,
    // params: inner_cone, outer_cone, cast_shadows and its number (`castsAs`), 0
    param_x: f32 = 0,
    param_y: f32 = 0,
    param_z: f32 = 0,
    param_w: f32 = 0,
};

/// `GpuLight.param_z`: over 0.5 for a light that casts a shadow. With it comes the lamp's number (gpu/lamp_numbers.zig); a sun has 0.
pub fn castsAs(casts: bool, number: u8) f32 {
    const told: f32 = @floatFromInt(number);
    return if (casts) 1 + told else 0 - told;
}

pub const Light = struct {
    ptr: *const anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        toGpu: *const fn (ptr: *const anyopaque) GpuLight,
    };

    /// Generate a VTable for a concrete light type at comptime.
    /// The type must have: `toGpu(*const T) GpuLight`.
    pub fn vtableFor(comptime T: type) VTable {
        return .{
            .toGpu = &struct {
                fn f(ptr: *const anyopaque) GpuLight {
                    const self: *const T = @ptrCast(@alignCast(ptr));
                    return self.toGpu();
                }
            }.f,
        };
    }

    /// Construct a Light interface from a concrete light type.
    pub fn init(pointer: anytype, comptime vtable_ptr: *const VTable) Light {
        const Ptr = @TypeOf(pointer);
        const info = @typeInfo(Ptr);
        if (info != .pointer) @compileError("expected pointer, got " ++ @typeName(Ptr));

        return .{
            .ptr = pointer,
            .vtable = vtable_ptr,
        };
    }

    pub fn toGpu(self: Light) GpuLight {
        return self.vtable.toGpu(self.ptr);
    }
};
