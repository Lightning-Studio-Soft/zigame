//! **Several pipelines that a frame waits for, made as one wait**
//! (docs/RENDERING.md → "Spikes"): on as many threads as there are processors,
//! while the window's own answers its system (`meanwhile.zig`). What makes a
//! pipeline only reads what it is made from, and fills a place of its own.
const std = @import("std");
const jobs = @import("../util/jobs.zig");
const loading = @import("../assets/loader.zig");
const meanwhile = @import("meanwhile.zig");
const pipeline_share = @import("pipeline_share.zig");

/// Have all `count` of them there: `work.make(place)` for every place that
/// `work.has(place)` says is empty, in any order. A page has no threads and
/// makes them in turn.
pub fn ensure(count: usize, work: anytype) void {
    var missing: usize = 0;
    for (0..count) |place| {
        if (work.has(place)) continue;
        missing += 1;
        if (comptime !loading.available) work.make(place);
    }
    if (missing == 0 or comptime !loading.available) return;
    pipeline_share.countMade(missing);
    const waited: pipeline_share.Wait = .begin();
    defer waited.end();
    const Work = @TypeOf(work);
    const All = struct {
        work: Work,
        count: usize,
        most: usize,
        next: std.atomic.Value(usize) = .init(0),

        pub fn run(self: *@This()) void {
            var helpers: [jobs.max_threads - 1]std.Thread = undefined;
            var helping: usize = 0;
            // This thread works too, so a machine that has none to spare is only
            // slower.
            while (helping + 1 < self.most) : (helping += 1) {
                helpers[helping] = std.Thread.spawn(.{}, help, .{self}) catch break;
            }
            self.help();
            for (helpers[0..helping]) |helper| helper.join();
        }

        fn help(self: *@This()) void {
            // The wait for all of them is counted once.
            const ordered = pipeline_share.ordered;
            pipeline_share.ordered = true;
            defer pipeline_share.ordered = ordered;
            while (true) {
                const place = self.next.fetchAdd(1, .monotonic);
                if (place >= self.count) return;
                if (!self.work.has(place)) self.work.make(place);
            }
        }
    };
    var all = All{ .work = work, .count = count, .most = @min(missing, jobs.defaultThreadCount()) };
    meanwhile.apart(&all);
}

test {
    _ = @import("together_tests.zig");
}
