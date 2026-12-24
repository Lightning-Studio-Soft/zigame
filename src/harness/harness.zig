//! The testing and debugging harness (docs/TESTING.md).
//!
//! Two users, one implementation:
//!
//! - a developer or a coding agent **in a terminal or CI**: `zigame test`,
//!   `zigame bench`, `zigame events`, `zigame run --record/--replay`, all
//!   headless, all with `--json`, all deterministic;
//! - the coding agent **hosted inside the editor**: the same capabilities as
//!   MCP tools (`inject_input`, `step`, `events`, `get_state`, `probe_pixels`,
//!   `run_tests`, `bench`) so it can verify its own work before it says done.
//!
//! Everything here is in the **core** tier (no GPU, no platform), so
//! `zig build test` covers it. The pieces:
//!
//! | file | what |
//! | --- | --- |
//! | `digest.zig` | `state_digest`: one order-independent number per world |
//! | `events.zig` | the event ring the trace, the CLI and `t.events()` read |
//! | `input.zig` | queued injected input, applied on the next stepped frame |
//! | `replay.zig` | the `.replay` file: a header plus one JSON line per event |
//! | `bench.zig` | per-system frame timings, the baseline file and its compare |
//! | `machine.zig` | which machine and build a baseline was recorded on (CPU, GPU, driver, OS, engine) |
//! | `guards.zig` | the NaN/inf guard and the wall-clock watchdog |
//! | `test_runner.zig` | the `zigame.test` Lua DSL and the runner behind `zigame test` |
//! | `screen_tests.zig` | what such a test asks of the screens by name: `t.click("Buy")`, `t.drag(…)`, `t.widget(…)` |
//! | `golden.zig` | golden-PNG comparison and pixel statistics over a frame |
//! | `output_file.zig` | where a run's trace, recording and timeline are written |
//! | `frame_spans.zig` | the per-frame, per-system span ring a timeline is kept in |
//! | `chrome_trace.zig` | that timeline as a Chrome trace (Perfetto, `chrome://tracing`) |
//! | `gpu_timings.zig` | what each GPU pass cost, added up over the frames |
//! | `steady.zig` | what the last second's frames take, without the few that stood out |
//! | `frame_window.zig` | the same of the frames a monitor or a run has: each system's time |
//! | `work_clock.zig` | a clock that leaves out what other programs had the processor for |
//! | `frame_report.zig` | why a frame is slow: the culprit and the next step in words, then the tables |
//! | `frame_history.zig` | the last ten minutes: each frame's time, and what happened in those that stood out |
//! | `memory_report.zig` | what holds the memory: by file and by kind, what grew, and the next step in words |
//! | `perf.zig` | the perf monitor: recent frames, the budget line, the sustained window and its warning |
//! | `pacing.zig` | how evenly a window host's frames reach the screen: interval percentiles, steps per frame, judder |
//! | `scale_scene.zig` | the generated 10,000 + 500 entity project Phase 18's targets are measured on |
//! | `street_scene.zig` | the generated street of 100,000 still objects behind its walls |
//! | `dense_scene.zig` | the generated town and forest (36 models, 3,900 placed) that drawing is measured on |
//! | `air_scenes.zig` | the four generated scenes made of air and sky: night street, valley, church, cave |
//! | `patience.zig` | how a test waits for another thread: no deadline, a line every minute naming the wait |
//! | `stack_depth.zig` | how many bytes of the stack a call takes, for a test that holds it to a number |
//! | `open_files.zig` | how many files this program has open, for a test that a piece of work closes its own |
const std = @import("std");

pub const digest = @import("digest.zig");
pub const events = @import("events.zig");
pub const input = @import("input.zig");
pub const replay = @import("replay.zig");
pub const bench = @import("bench.zig");
pub const machine = bench.machine;
pub const guards = @import("guards.zig");
pub const golden = @import("golden.zig");
pub const test_runner = @import("test_runner.zig");
pub const screen_tests = @import("screen_tests.zig");
pub const output_file = @import("output_file.zig");
pub const frame_spans = @import("frame_spans.zig");
pub const chrome_trace = @import("chrome_trace.zig");
pub const perf = @import("perf.zig");
pub const frame_report = @import("frame_report.zig");
pub const frame_history = @import("frame_history.zig");
pub const memory_report = @import("memory_report.zig");
pub const gpu_timings = @import("gpu_timings.zig");
pub const steady = @import("steady.zig");
pub const work_clock = @import("work_clock.zig");
pub const parts = @import("parts.zig");
pub const picture_work = @import("picture_work.zig");
pub const pacing = @import("pacing.zig");
pub const scale_scene = @import("scale_scene.zig");
pub const street_scene = @import("street_scene.zig");
pub const dense_scene = @import("dense_scene.zig");
pub const land_scene = @import("land_scene.zig");
pub const air_scenes = @import("air_scenes.zig");
pub const patience = @import("patience.zig");
pub const stack_depth = @import("stack_depth.zig");
pub const open_files = @import("open_files.zig");

pub const EventLog = events.EventLog;
pub const EventKind = events.Kind;
pub const InjectedInput = input.InjectedInput;
pub const Replay = replay.Replay;
pub const FrameBudget = bench.FrameBudget;
pub const SystemTimings = bench.SystemTimings;
pub const FrameSpans = frame_spans.FrameSpans;
pub const WorkClock = work_clock.WorkClock;

/// Hash the world's whole state into one number (docs/TESTING.md).
pub const worldDigest = digest.worldDigest;

test {
    std.testing.refAllDecls(@This());
    _ = digest;
    _ = events;
    _ = input;
    _ = replay;
    _ = bench;
    _ = patience;
    _ = stack_depth;
    _ = open_files;
    _ = machine;
    _ = guards;
    _ = golden;
    _ = test_runner;
    _ = screen_tests;
    _ = output_file;
    _ = frame_spans;
    _ = chrome_trace;
    _ = perf;
    _ = parts;
    _ = picture_work;
    _ = frame_report;
    _ = frame_history;
    _ = memory_report;
    _ = gpu_timings;
    _ = steady;
    _ = @import("frame_window.zig");
    _ = work_clock;
    _ = pacing;
    _ = scale_scene;
    _ = street_scene;
    _ = dense_scene;
    _ = air_scenes;
}
