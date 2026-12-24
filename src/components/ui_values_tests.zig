//! The widgets that hold a value, as components: `slider.zig`, `toggle.zig`, `tabs.zig`,
//! `dropdown.zig`.
const std = @import("std");
const components = @import("mod.zig");

const Slider = components.Slider;
const Toggle = components.Toggle;
const Tabs = components.Tabs;
const Dropdown = components.Dropdown;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "components.ui_values: a slider's number is on a step, and its two ends are always there" {
    const slider = Slider{ .min = 0, .max = 1, .step = 0.3 };
    try expectEqual(@as(f64, 0), slider.numberAt(0));
    try expectEqual(@as(f64, 0.3), slider.numberAt(0.25));
    try expectEqual(@as(f64, 0.6), slider.numberAt(0.5));
    try expectEqual(@as(f64, 0.9), slider.numberAt(0.99));
    // 1 is no multiple of 0.3, and a volume must go all the way up.
    try expectEqual(@as(f64, 1), slider.numberAt(1));
    try expectEqual(@as(f64, 1), slider.numberAt(7));
    try expectEqual(@as(f64, 0), slider.numberAt(-7));
    try expectEqual(@as(f64, 0), slider.numberAt(std.math.nan(f64)));
}

test "components.ui_values: ten steps of a tenth are one, and back again nothing" {
    const slider = Slider{ .min = 0, .max = 1, .step = 0.1 };
    var number: f64 = 0;
    for (0..10) |_| number = slider.stepped(number, 1);
    try expectEqual(@as(f64, 1), number);
    try expectEqual(@as(f64, 1), slider.stepped(number, 1));
    for (0..10) |_| number = slider.stepped(number, -1);
    try expectEqual(@as(f64, 0), number);
    // One with no step goes by a twentieth of its way.
    const free = Slider{ .min = 0, .max = 200 };
    try expectEqual(@as(f64, 110), free.stepped(100, 1));
}

test "components.ui_values: a slider may count down, and one with no way to go stays" {
    const down = Slider{ .min = 10, .max = 0, .step = 4 };
    try expectEqual(@as(f64, 10), down.numberAt(0));
    try expectEqual(@as(f64, 6), down.numberAt(0.35));
    try expectEqual(@as(f64, 6), down.stepped(10, 1));
    try expectEqual(@as(f64, 0), down.numberAt(1));
    try expectEqual(@as(f32, 0.5), down.shareOf(5));

    const still = Slider{ .min = 3, .max = 3, .step = 1 };
    try expectEqual(@as(f32, 0), still.shareOf(3));
    try expectEqual(@as(f64, 3), still.stepped(3, 1));
    // A step longer than all of it still reaches both ends.
    const coarse = Slider{ .min = 0, .max = 1, .step = 5 };
    try expectEqual(@as(f64, 1), coarse.stepped(0, 1));
    try expectEqual(@as(f64, 0), coarse.stepped(1, -1));
}

test "components.ui_values: numbers a file should not have stop nothing" {
    const wild = Slider{ .min = -std.math.inf(f32), .max = std.math.inf(f32), .step = std.math.nan(f32) };
    try expectEqual(@as(f32, 0), wild.shareOf(1));
    try std.testing.expect(std.math.isFinite(wild.numberAt(0.5)));
    try std.testing.expect(std.math.isFinite(wild.stepped(0, 1)));
}

test "components.ui_values: what stands for nothing stands for its label" {
    var radio = Toggle{ .kind = .radio };
    components.ui_common.setString(&radio.label, &radio.label_len, "Hard");
    try expectEqualStrings("Hard", radio.getValue());
    components.ui_common.setString(&radio.value, &radio.value_len, "hard");
    try expectEqualStrings("hard", radio.getValue());

    var tabs = Tabs{};
    try std.testing.expect(tabs.add(.of("Bag", "")));
    try std.testing.expect(tabs.add(.of("Map", "map")));
    try expectEqualStrings("Bag", tabs.getTabs()[0].getValue());
    try expectEqualStrings("map", tabs.getTabs()[1].getValue());
    for (2..components.tabs_mod.max_tabs) |_| try std.testing.expect(tabs.add(.of("More", "")));
    // There is no room for another, and it says so.
    try std.testing.expect(!tabs.add(.of("Too many", "")));

    var dropdown = Dropdown{};
    try std.testing.expect(dropdown.add(.of("Mage", "")));
    try expectEqualStrings("Mage", dropdown.getOptions()[0].getValue());
    // The rows of a table are named by `name` and stand for `id` unless told otherwise.
    try expectEqualStrings("{item.name}", dropdown.getItemLabel());
    try expectEqualStrings("{item.id}", dropdown.getItemValue());
}
