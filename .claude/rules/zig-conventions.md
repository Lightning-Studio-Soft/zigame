---
paths:
  - "**/*.zig"
---

## Zig coding conventions

- **Safety:** no unsafe unless required (document why); errors are values, never ignored;
  `unreachable` only for impossible states; return errors, don't panic.
- **Naming:** `PascalCase` types, `camelCase` functions, `snake_case` constants and files;
  **no single-letter variables**.
- **Memory:** allocators passed explicitly; ownership documented; creator calls `deinit()`;
  no hidden allocations; prefer fixed-size arrays when the size is comptime-known.
- **Types:** `math.Vec` = `@Vector(4, f32)`; `math.Mat` = `[4]F32x4` row-major (transpose
  before GPU upload with `math.matToColMajor`); `Transform` = position + quaternion + scale.
  GPU structs are `extern struct` with plain `f32` fields, constructors that accept `Vec`, and
  `comptime` size asserts.
- **A vector wider than 128 bits is a local, never a field** (`@Vector(8, f32)`, `@Vector(16, u32)`):
  keep `[8]f32` and make the vector where you compute. On arm64 (every Mac) the pinned Zig aligns such
  a vector to 16 bytes and LLVM to 32, so a function that returns `error!T` with one inside `T` loses its
  error, and a constant table of such structs reads wrong bytes. x86-64 never shows it.
- **Modules:** one concept per file; import from parent paths; re-export in module roots;
  C deps come from Zig packages (`zwgpu`, `sdl3`), never `@cImport` (removed in Zig 0.17).
- **Tests:** in `_tests.zig` siblings pulled in with `test { _ = @import("x_tests.zig"); }`;
  `refAllDecls(@This())` in module roots (it references decls, not `test` blocks); test names
  describe behaviour. A file reached only through a nested namespace must be named from its
  module's test block, or its tests never run — `test_reachability_tests.zig` fails `test:all`
  for a `_tests.zig` no test root reaches.
- **Style:** `///` on all public decls; `const` over `var`; `zig fmt` is the linter.
- **Design system:** widgets are value-type builders (copy-on-set setters, terminal
  `draw()`), each owning its styling via `tokens.current`; see `../dvui-ds/AGENTS.md`.

