//! A transition's `when`: what reads, what does not and why, and what holds.
const std = @import("std");
const condition = @import("states_condition.zig");

const testing = std.testing;

fn all(text: []const u8, out: []condition.Condition) !usize {
    var conditions = condition.Iterator.init(text);
    var count: usize = 0;
    while (try conditions.next()) |one| {
        out[count] = one;
        count += 1;
    }
    return count;
}

test "states condition: a when reads as conditions separated by commas or &&" {
    var out: [8]condition.Condition = undefined;
    const count = try all("speed > 0.1, grounded && !crouch, jump, time >= 0.5, not wet", &out);
    try testing.expectEqual(@as(usize, 6), count);
    try testing.expectEqualStrings("speed", out[0].name);
    try testing.expectEqual(condition.Op.gt, out[0].op);
    try testing.expectApproxEqAbs(@as(f32, 0.1), out[0].value, 1e-6);
    try testing.expectEqual(condition.Op.truthy, out[1].op);
    try testing.expectEqualStrings("crouch", out[2].name);
    try testing.expectEqual(condition.Op.falsy, out[2].op);
    try testing.expectEqual(condition.Subject.parameter, out[3].subject);
    try testing.expectEqual(condition.Subject.time, out[4].subject);
    try testing.expectEqual(condition.Op.ge, out[4].op);
    try testing.expectEqual(condition.Op.falsy, out[5].op);
    try testing.expectEqualStrings("wet", out[5].name);
}

test "states condition: every comparison, true and false, = as ==, and a trailing comma" {
    var out: [8]condition.Condition = undefined;
    const count = try all("a<1,b<=2,c>3,d>=4,e==5,f!=6,g=true,h == false,", &out);
    try testing.expectEqual(@as(usize, 8), count);
    const ops = [_]condition.Op{ .lt, .le, .gt, .ge, .eq, .ne, .eq, .eq };
    for (ops, out[0..8]) |op, one| try testing.expectEqual(op, one.op);
    try testing.expectEqual(@as(f32, 1), out[6].value);
    try testing.expectEqual(@as(f32, 0), out[7].value);
}

test "states condition: an empty when holds at once" {
    var out: [8]condition.Condition = undefined;
    try testing.expectEqual(@as(usize, 0), try all("", &out));
    try testing.expectEqual(@as(usize, 0), try all("   ", &out));
}

test "states condition: what does not read says why" {
    try testing.expectError(error.MissingName, condition.validate("speed > 1,, jump"));
    try testing.expectError(error.MissingName, condition.validate("> 2"));
    try testing.expectError(error.BadValue, condition.validate("speed >"));
    try testing.expectError(error.BadValue, condition.validate("speed > fast"));
    try testing.expectError(error.BadName, condition.validate("speed ~ 2"));
    try testing.expectError(error.BadName, condition.validate("!speed > 2"));
    try testing.expectError(error.FinishedCompared, condition.validate("finished > 0"));
    try testing.expectError(error.NumberAlone, condition.validate("time"));
    try testing.expectError(error.NumberAlone, condition.validate("progress"));
    try testing.expectError(error.TooMany, condition.validate("a,b,c,d,e,f,g,h,i"));
    try testing.expect(condition.describe(error.MissingName).len > 0);
}

test "states condition: holds compares the value it is given" {
    const greater = try condition.parseOne("speed > 2");
    try testing.expect(condition.holds(greater, 2.5));
    try testing.expect(!condition.holds(greater, 2));
    const flag = try condition.parseOne("grounded");
    try testing.expect(condition.holds(flag, 1));
    try testing.expect(!condition.holds(flag, 0));
    const not_flag = try condition.parseOne("!grounded");
    try testing.expect(condition.holds(not_flag, 0));
    try testing.expect(!condition.holds(not_flag, 1));
    try testing.expect(condition.isReserved("finished") and condition.isReserved("time") and condition.isReserved("progress"));
    try testing.expect(!condition.isReserved("speed"));
}
