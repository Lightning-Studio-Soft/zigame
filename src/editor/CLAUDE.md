# src/editor/: the editor's UI rule

- ⚠ **The editor's UI is measured, not photographed**, and keyboard-reachable: every padding
  and size goes through `src/editor/layout.zig`; `tests/ui/lint-baseline.json` only shrinks;
  a new control is a tab stop, a new floating panel takes the keyboard and closes on Esc,
  nothing consumes Tab; a test that changes the design system's tokens (a process global)
  puts them back. Text sizes are the type scale's steps only (body `md` = 13 px;
  `type_scale_tests.zig`); a sentence goes through `theme_dvui.words` (it wraps, never ends
  in "…"), words that may end in "…" (a path, a name) through `theme_dvui.oneLine` with a
  comment saying why (`ui_lint.wordsCut` reports any other cut label), and a picture is drawn
  at its natural size (`ds.imageNaturalSize`)
  [docs/TESTING.md → "The UI dump and lint"].
- ⚠ **A glass scene is opened with `glass_capture.begin`**, never `ds.glassScene(…).begin()`: the layout
  pass can't draw, and a backdrop captured there is blank and is kept, so the sheet has no blur. A new
  sheet joins `preview_sheets.Sheet`, a new setting `settings_catalog.zig` (its page, its name, the words
  the search finds it by) [docs/TESTING.md → "The blur under a sheet"].

