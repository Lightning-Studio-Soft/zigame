//! Where the places of a level are on its mesh, and back: with the shift of a
//! floating origin, and in a side view all on the one plane everybody walks on
//! (docs/NAVIGATION.md → "A side view").
const settings_mod = @import("settings.zig");

pub const Lay = struct {
    /// What a floating origin has moved the level by so far, in metres.
    origin: [3]f32 = .{ 0, 0, 0 },
    /// A side view (a 2D project): z says what is drawn over what, and nobody
    /// walks along it.
    flat: bool = false,

    /// Whether a floating origin has moved the level at all.
    pub fn isMoved(self: *const Lay) bool {
        return self.origin[0] != 0 or self.origin[2] != 0;
    }

    /// A place in the level as the mesh has it.
    pub fn on(self: *const Lay, place: [3]f32) [3]f32 {
        return .{
            place[0] + self.origin[0],
            place[1] + self.origin[1],
            if (self.flat) settings_mod.side_z else place[2] + self.origin[2],
        };
    }

    /// A place on the mesh as the level has it; 0 is every z of a side view.
    pub fn off(self: *const Lay, place: [3]f32) [3]f32 {
        return .{
            place[0] - self.origin[0],
            place[1] - self.origin[1],
            if (self.flat) 0 else place[2] - self.origin[2],
        };
    }

    /// What `held` on the mesh leaves out of a place in the level, x and z. Far
    /// from where the level began two numbers are farther apart than a step is
    /// long (3 cm at 500 km), and near the floating origin they are not.
    pub fn rest(self: *const Lay, place: [3]f32, held: [3]f32) @Vector(2, f32) {
        return .{
            place[0] - (held[0] - self.origin[0]),
            if (self.flat) 0 else place[2] - (held[2] - self.origin[2]),
        };
    }

    /// The same for a picture: the ground of a side view has a little depth.
    pub fn drawn(self: *const Lay, place: [3]f32) [3]f32 {
        var result = self.off(place);
        if (self.flat) result[2] = place[2] - settings_mod.side_z;
        return result;
    }
};

test {
    _ = @import("side_view_tests.zig");
}
