/// Camera interface — runtime-polymorphic camera trait.
///
/// Any type can implement this by providing a VTable. Built-in implementations:
/// `PerspectiveCamera` and `OrthographicCamera`. Users can create custom cameras
/// by constructing a `Camera` with their own vtable.
///
/// ## Example: custom camera
/// ```zig
/// const MyCamera = struct {
///     // ... your fields ...
///
///     pub fn camera(self: *MyCamera) Camera {
///         return Camera.init(self, &vtable);
///     }
///
///     const vtable = Camera.VTable{
///         .viewMatrix = &viewMatrixImpl,
///         .projectionMatrix = &projectionMatrixImpl,
///         .position = &positionImpl,
///     };
///
///     fn viewMatrixImpl(ptr: *const anyopaque) Mat {
///         const self: *const MyCamera = @ptrCast(@alignCast(ptr));
///         // ... return your view matrix
///     }
///     // ... etc
/// };
/// ```
const math = @import("../../math/vec.zig");
const zm = @import("zmath");

pub const Vec = math.Vec;
pub const Mat = math.Mat;

pub const Camera = struct {
    ptr: *const anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        viewMatrix: *const fn (ptr: *const anyopaque) Mat,
        projectionMatrix: *const fn (ptr: *const anyopaque, aspect: f32) Mat,
        position: *const fn (ptr: *const anyopaque) Vec,
    };

    /// Generate a VTable for a concrete camera type at comptime.
    /// The type must have: `viewMatrix(*const T) Mat`, `projectionMatrix(*const T, f32) Mat`, `position(*const T) Vec`.
    pub fn vtableFor(comptime T: type) VTable {
        return .{
            .viewMatrix = &struct {
                fn f(ptr: *const anyopaque) Mat {
                    const self: *const T = @ptrCast(@alignCast(ptr));
                    return self.viewMatrix();
                }
            }.f,
            .projectionMatrix = &struct {
                fn f(ptr: *const anyopaque, aspect: f32) Mat {
                    const self: *const T = @ptrCast(@alignCast(ptr));
                    return self.projectionMatrix(aspect);
                }
            }.f,
            .position = &struct {
                fn f(ptr: *const anyopaque) Vec {
                    const self: *const T = @ptrCast(@alignCast(ptr));
                    return self.position();
                }
            }.f,
        };
    }

    /// Construct a Camera interface from a concrete camera type.
    pub fn init(pointer: anytype, comptime vtable_ptr: *const VTable) Camera {
        const Ptr = @TypeOf(pointer);
        const info = @typeInfo(Ptr);
        if (info != .pointer) @compileError("expected pointer, got " ++ @typeName(Ptr));

        return .{
            .ptr = pointer,
            .vtable = vtable_ptr,
        };
    }

    pub fn viewMatrix(self: Camera) Mat {
        return self.vtable.viewMatrix(self.ptr);
    }

    pub fn projectionMatrix(self: Camera, aspect: f32) Mat {
        return self.vtable.projectionMatrix(self.ptr, aspect);
    }

    pub fn viewProjection(self: Camera, aspect: f32) Mat {
        return zm.mul(self.viewMatrix(), self.projectionMatrix(aspect));
    }

    pub fn position(self: Camera) Vec {
        return self.vtable.position(self.ptr);
    }
};
