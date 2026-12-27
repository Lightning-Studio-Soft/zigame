//! A small CPU depth buffer keeps marks on the visible side, even when the
//! skin has no UVs. Four orthographic views share one scale.
const std = @import("std");
const space = @import("space.zig");
const report = @import("report.zig");
const Point = space.Point;
const side = 512;
const width = side * 4;
const number = space.number;
const Sheet = struct {
    rgba: []u8,
    depth: []f64,
    center: Point,
    zoom: f64,
    view: usize,
    fn project(self: Sheet, point: Point) Point {
        const local = space.sub(point, self.center);
        const right = ([4]f64{ local[0], -local[2], -local[0], local[2] })[self.view];
        return .{ side / 2 + right * self.zoom, side / 2 - local[1] * self.zoom, self.forward(local) };
    }
    fn forward(self: Sheet, normal: Point) f64 {
        return ([4]f64{ normal[2], normal[0], -normal[2], -normal[0] })[self.view];
    }
    fn pixel(self: Sheet, column: usize, row: usize) usize {
        return row * width + self.view * side + column;
    }
    fn index(coord: f64) usize {
        return @intFromFloat(std.math.clamp(coord, 0, side - 1));
    }
    fn triangle(self: Sheet, part: report.Part, face: report.Face, budget: *usize) !void {
        var box: space.Bounds = .{};
        var vertices: [3]Point = undefined;
        var shade: [3]f64 = undefined;
        for (face, &vertices, &shade) |id, *vertex, *light| {
            const source = part.vertices[id];
            vertex.* = self.project(source.point);
            box.push(vertex.*);
            light.* = 0.8 * self.forward(source.normal) + 0.6 * source.normal[1];
        }
        const left = space.sub(vertices[1], vertices[0]);
        const right = space.sub(vertices[2], vertices[0]);
        const det = left[0] * right[1] - left[1] * right[0];
        if (@abs(det) < 1e-10) return;
        const columns = index(@ceil(box.high[0])) + 1 - index(box.low[0]);
        const rows = index(@ceil(box.high[1])) + 1 - index(box.low[1]);
        if (columns * rows > budget.*) return error.PictureTooComplex;
        budget.* -= columns * rows;
        for (index(box.low[1])..index(@ceil(box.high[1])) + 1) |row| for (index(box.low[0])..index(@ceil(box.high[0])) + 1) |col| {
            const dx = number(col) - vertices[0][0];
            const dy = number(row) - vertices[0][1];
            const second = (dx * right[1] - dy * right[0]) / det;
            const third = (left[0] * dy - left[1] * dx) / det;
            if (second < 0 or third < 0 or second + third > 1) continue;
            const depth = vertices[0][2] + second * left[2] + third * right[2];
            const id = self.pixel(col, row);
            if (depth < self.depth[id]) continue;
            self.depth[id] = depth;
            const light = shade[0] * (1 - second - third) + shade[1] * second + shade[2] * third;
            const level: u8 = @intFromFloat(78 + 137 * std.math.clamp(light, 0, 1));
            @memset(self.rgba[id * 4 ..][0..3], level);
        };
    }
    fn mark(self: Sheet, point: Point) void {
        const projected = self.project(point);
        const column = index(@round(projected[0]));
        const row = index(@round(projected[1]));
        if (projected[2] < self.depth[self.pixel(column, row)] - 0.012) return;
        for (row -| 2..@min(row + 3, side)) |dy| for (column -| 2..@min(column + 3, side)) |dx| {
            const start = self.pixel(dx, dy) * 4;
            self.rgba[start..][0..3].* = .{ 224, 24, 44 };
        };
    }
};
pub fn draw(arena: std.mem.Allocator, parts: []const report.Part, marks: []const Point) ![]u8 {
    var box: space.Bounds = .{};
    for (parts) |part| for (part.vertices) |vertex| box.push(vertex.point);
    const rgba = try arena.alloc(u8, width * side * 4);
    @memset(rgba, 238);
    for (0..width * side) |index| rgba[index * 4 + 3] = 255;
    const depth = try arena.alloc(f64, width * side);
    @memset(depth, -std.math.inf(f64));
    var budget: usize = 150_000_000;
    for (0..4) |view| {
        const sheet: Sheet = .{ .rgba = rgba, .depth = depth, .center = box.center(), .zoom = side * 0.92 / @max(1e-9, box.span()), .view = view };
        for (parts) |part| for (part.faces) |face| try sheet.triangle(part, face, &budget);
        for (marks) |point| sheet.mark(point);
    }
    return @import("../image/png.zig").encodeRgba(arena, width, side, rgba);
}
