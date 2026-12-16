---
name: ds-widget
description: Scaffold or modify a dvui-ds design-system widget — builder-pattern widget file, unit tests, ds.zig export, and a storybook page. Use when adding or changing a component in vendor/dvui-ds (buttons, inputs, panels, layout, etc.).
---

# Add / modify a dvui-ds widget

All work here is in `vendor/dvui-ds` (a standalone Zig package with its own build).
Read `vendor/dvui-ds/AGENTS.md` first for the conventions. Use the most recent
widget, `src/widgets/text_input.zig`, as the canonical template.

## The dvui-ds widget contract

- **Value-type builder.** A free function `pub fn <name>(src, ...) <Name>` returns
  a `<Name>` struct of plain fields with defaults. Setters take `self` **by
  value**, copy it, mutate the copy, return it (copy-on-set — never mutate `self`
  in place). A terminal `draw()` renders (and for layout widgets returns a handle
  with `deinit()`).
- **`@src()` for identity.** Builders take `src: std.builtin.SourceLocation`;
  callers pass `@src()`. When a widget draws multiple dvui children, derive an
  `id_extra` from `src` (see text_input.zig) so instances stay unique.
- **Widget owns its styling.** All look/spacing lives in this file's `opts()` /
  resolver functions, reading `tokens.current`. Never read raw colors in `ds.zig`
  or put per-widget logic in `tokens.zig`.
- **Tokens, not literals.** Use `Variant` (`filled`, `outlined`, `ghost`,
  `danger`, `accent_ghost`), `Size` (`sm`, `md`, `lg`), and `theme.space_*` /
  `radius_*` / `font_size_*` / color tokens — not hard-coded numbers/colors,
  except documented CSS-spec pixel values (see text_input's per-size table).
- **Conventions:** no single-letter vars, no unsafe, `pub` only for cross-file
  use, `///` doc comment with a usage example on the builder.

## Steps

1. **Widget file** — `src/widgets/<name>.zig`:
   - `pub fn <name>(src, ...) <Name>` returning the struct.
   - Struct: fields with sensible defaults; copy-on-set setters (`size`, `variant`,
     `disabled`, etc. as the widget needs); `pub fn draw(self) ...`.
   - A private `opts()`/resolver reading `tokens.current`.
   - End the file with `test { _ = @import("<name>_tests.zig"); }`.

2. **Tests** — `src/widgets/<name>_tests.zig`. Import the widget, exercise the
   builder/resolvers. Model on `button_tests.zig` / `text_input_tests.zig`. Name
   tests by behavior. Builders are pure value types, so most logic is unit-testable
   without a live dvui frame.

3. **Export** — in `src/ds.zig` add
   `pub const <name> = @import("widgets/<name>.zig").<name>;` (plus any public
   types like `<Name>Style`). If `refAllDecls` doesn't pull the tests in, add
   `_ = @import("widgets/<name>_tests.zig");` to the `test {}` block in `ds.zig`.

4. **Storybook page** — showcase it so it's visually verifiable:
   - `example/pages/<name>.zig` with `pub fn draw() void` (model on
     `example/pages/buttons.zig`): show variants, sizes, and states.
   - Register in `example/pages/pages.zig`:
     `pub const <name> = @import("<name>.zig");`
   - In `example/main.zig`: add the `Page` enum value, a sidebar
     `router.link(@src(), .<name>, "Display Name");`, and a `switch` arm
     `.<name> => pages.<name>.draw(),`.

5. **Verify** (from `vendor/dvui-ds`):
   ```bash
   zig fmt src/ example/
   zig build test       # widget tests must pass
   zig build example    # storybook must build (and render the new page)
   ```

## When only modifying an existing widget

Edit the widget file + its `_tests.zig`, then run `zig build test`. If you changed
the public API (a new setter, renamed field), update its storybook page and any
parent-engine usage in `../../src/editor`. Run `zig fmt` and `zig build test`.

## Notes

- Don't add widget logic to `tokens.zig` — only the `Theme` struct and shared enums.
- Layout widgets (`row`, `column`, `panel`, `toolbar`) return a handle; document
  the `defer handle.deinit();` requirement in the doc comment.
- After verifying, report exactly which files changed and the test result.
