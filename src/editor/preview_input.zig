//! **Pointer and keyboard input on the picture**: `processInput` (click-to-pick, box
//! select, the fly / orbit / pan camera, the wheel), the one selection kept in step both
//! ways, Esc as a stack, the shortcut table's dispatch and the keys fed to a running
//! game's scripts.
//!
//! Methods of `PreviewPane`, re-declared on it (`preview_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const editor_motion = @import("motion.zig");
const theme_dvui = @import("theme_dvui.zig");
const sdl3 = @import("sdl3");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const preview_scene = @import("preview_scene.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const sdl_keys = @import("../runtime/sdl_keys.zig");
const local_players = @import("../runtime/local_players.zig");
const input_map = @import("../runtime/input_map.zig");
const layout = @import("layout.zig");
const gizmo_mod = @import("gizmo.zig");
const screen_edit = @import("screen_edit.zig");
const shortcuts = @import("shortcuts.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const time_controls = @import("../ops/time_controls.zig");
const context_mod = @import("context.zig");
const Context = context_mod.Context;
const FlyCamera = preview_scene.FlyCamera;
const log = @import("../util/log.zig").scoped(.preview);
const notice_bytes: usize = context_mod.DirectEdits.caption_bytes;
const preview_pane = @import("preview_pane.zig");
const preview_copies = @import("preview_copies.zig");
const PreviewPane = preview_pane.PreviewPane;
const scenePoint = preview_pane.scenePoint;
const boxTravelled = preview_pane.boxTravelled;

/// **Is the pointer on a window drawn over the picture?** A popover (the
/// agent and model picker), a menu or a dialog over the picture owns the
/// mouse under it: a wheel that scrolls the picker's list must not also move
/// the camera or reach the game, and a click on it picks nothing behind it.
/// dvui marks every mouse event with the window on top at its point; the
/// picture is in the window it is drawn in (`eventMatch` checks the same).
fn overAnotherWindow(mouse: dvui.Event.Mouse) bool {
    return mouse.floating_win != dvui.subwindowCurrentId();
}

/// Click-to-pick, the gizmo, box select, the camera (look / orbit / pan /
/// dolly) and the keyboard. Called *after* the overlay bar and the drawer
/// have drawn (see the call site in `draw`), so a click, drag or wheel
/// already claimed by one of their widgets (`event.handled`) never also
/// reaches the scene underneath.
pub fn processInput(self: *PreviewPane, ctx: *Context, area: *dvui.WidgetData, rect: dvui.Rect.Physical) void {
    // Selection can change through the tree or an agent while the pointer
    // still owns a drag. Stop applying its captured transforms immediately.
    if (self.gizmo.isDragging() and !self.dragSelectionValid()) {
        self.finishGizmoDrag();
        self.gizmo.hover = null;
    }
    // The 3D viewport minus the drawer's current on-screen footprint:
    // camera look/dolly and picking are scoped to this, so an open
    // drawer's own scroll area, sliders and text fields keep their wheel
    // and click events instead of losing them to the scene underneath.
    const viewport = self.viewportRect(rect);
    const view = self.gizmoView(rect);
    const frame = self.gizmoFrame(view);
    const session = self.scene.session;
    if (session.frame != self.game_input_frame or session.play_state != .playing) {
        self.game_taps.clear();
        self.game_look = .{};
        self.game_input_frame = session.frame;
    }
    session.ui_width = @intFromFloat(@max(1, rect.w));
    session.ui_height = @intFromFloat(@max(1, rect.h));
    const game_ui = session.play_state == .playing and session.screens.capturesInput();
    // A capturing game screen is up (playing, or paused from the tool bar):
    // the picture is the game's. Whatever gesture it interrupted ends here
    // — its release is about to be swallowed below, and a gizmo left
    // holding the handle moved the object on the next mouse move.
    const picture_is_game = self.pictureBelongsToGame();
    if (picture_is_game) self.endPictureGestures(ctx);

    // Who the person turned to, and the pointer lock, before anything else
    // reads this frame's presses and keys: the Esc that releases a lock is
    // used up here, so the game and the Esc stack never see it.
    if (ctx.settle_pass) {
        noteGameFocus(self, viewport);
        stepPointerLock(self, ctx, area, rect, viewport);
    }
    // **Play input follows focus, not hover.** The game has the keys while
    // it plays and the person last turned to it, wherever the pointer is
    // (`noteGameFocus`); a text field taking text keeps them.
    const game_keys = gameHasKeys(self, ctx);

    if (game_keys) {
        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key or event.evt.key.action != .down) continue;
            const key = event.evt.key;
            if (key.mod.control() or key.mod.alt() or key.mod.command()) continue;
            const name: ?[]const u8 = switch (key.code) {
                .escape => if (!@import("../runtime/standalone.zig").escapeQuits(session)) "Escape" else null,
                .enter, .kp_enter => if (game_ui) "Return" else null,
                .space => if (game_ui) "Space" else null,
                .up => if (game_ui) "Up" else null,
                .down => if (game_ui) "Down" else null,
                .left => if (game_ui) "Left" else null,
                .right => if (game_ui) "Right" else null,
                else => null,
            };
            if (name) |raw| {
                self.game_taps.add(raw);
                event.handle(@src(), area);
            }
        }
    }

    for (dvui.events()) |*event| {
        if (event.evt != .mouse) continue;
        const mouse = event.evt.mouse;
        const local_x = mouse.p.x - rect.x;
        const local_y = mouse.p.y - rect.y;
        // Locked, the pointer is the game's wherever it was left: every
        // button and the wheel go to it, and to nothing of the editor's.
        const locked = self.pointer_lock.locked;
        // A drag the picture holds keeps its events wherever the pointer
        // goes; otherwise a window over the picture owns what is under it.
        const held = if (event.target_widgetId) |id| id == area.id else false;
        if (!locked and !held and !self.looking and overAnotherWindow(mouse)) continue;
        if (!event.handled and (locked or scenePoint(viewport, self.bar_rect, mouse.p))) {
            if (session.play_state == .playing) switch (mouse.action) {
                .press => switch (mouse.button) {
                    .left => self.game_taps.add("Mouse1"),
                    .right => self.game_taps.add("Mouse2"),
                    .middle => self.game_taps.add("Mouse3"),
                    else => {},
                },
                .wheel_y => |dy| {
                    if (dy != 0) self.game_taps.setAxis(@import("../runtime/input_map.zig").mouse_wheel_axis, dy);
                },
                else => {},
            };
            // The screen's, and only the screen's: no pick, no box, no
            // gizmo, no camera. Paused from the tool bar the click goes
            // nowhere — the menu still covers the level.
            if (picture_is_game or locked) {
                if (mouse.action == .press) dvui.focusWidget(null, null, event.num);
                event.handle(@src(), area);
                continue;
            }
        }
        switch (mouse.action) {
            .press => switch (mouse.button) {
                .left => {
                    if (event.handled or !scenePoint(viewport, self.bar_rect, mouse.p)) continue;
                    // Clicking the picture takes the keyboard off the
                    // composer, so the shortcuts and the fly keys reach the
                    // scene right away.
                    dvui.focusWidget(null, null, event.num);
                    self.snapping = shortcuts.primaryHeld(mouse.mod);
                    if (self.screen_nodes.items.len > 0) {
                        self.beginScreenEdit(ctx, rect, mouse.p, mouse.mod);
                        dvui.captureMouse(area, event.num);
                        event.handle(@src(), area);
                        continue;
                    }
                    // 1. A gizmo handle wins over everything: it is drawn on
                    //    top and it is what the pointer was aimed at.
                    //    Not while copies are placed: they land where the click is.
                    if (!mouse.mod.alt() and preview_copies.placingFor(self) == null) {
                        if (frame) |live| {
                            if (self.gizmo.beginDrag(live, view, local_x, local_y)) {
                                self.captureDragStart();
                                dvui.captureMouse(area, event.num);
                                event.handle(@src(), area);
                                continue;
                            }
                        }
                    }
                    // 2. Alt + drag orbits the camera around the selection.
                    if (mouse.mod.alt()) {
                        self.orbiting = true;
                        self.orbit_pivot = self.selectionPivot();
                        dvui.captureMouse(area, event.num);
                        event.handle(@src(), area);
                        continue;
                    }
                    // 3. Ctrl + drag on empty space is a box select; a plain
                    //    press may still turn out to be a click.
                    if (shortcuts.primaryHeld(mouse.mod)) {
                        self.box_origin = mouse.p;
                        self.box_current = mouse.p;
                    }
                    self.click_press_pos = mouse.p;
                },
                .middle => {
                    if (event.handled or !scenePoint(viewport, self.bar_rect, mouse.p)) continue;
                    self.panning = true;
                    dvui.captureMouse(area, event.num);
                    event.handle(@src(), area);
                },
                .right => {
                    if (event.handled or !scenePoint(viewport, self.bar_rect, mouse.p)) continue;
                    self.looking = true;
                    dvui.captureMouse(area, event.num);
                    event.handle(@src(), area);
                    ctx.window.setRelativeMouse(true);
                    // Discard the motion accumulated before the drag started.
                    _ = sdl3.mouse.getRelativeState();
                },
                else => {},
            },
            .release => switch (mouse.button) {
                .left => {
                    if (self.screen_drag) |drag| {
                        self.applyScreenDrag(.{ local_x, local_y });
                        if (self.screen_drag.?.changed) self.recordDirectEdit(if (drag.resizing) "Resized widget" else "Moved widget");
                        self.screen_drag = null;
                        dvui.captureMouse(null, event.num);
                        event.handle(@src(), area);
                    } else if (self.screen_nodes.items.len > 0) {
                        dvui.captureMouse(null, event.num);
                    } else if (self.gizmo.isDragging()) {
                        self.applyGizmoDrag(view, local_x, local_y);
                        self.finishGizmoDrag();
                        dvui.captureMouse(null, event.num);
                        event.handle(@src(), area);
                    } else if (self.orbiting) {
                        self.orbiting = false;
                        dvui.captureMouse(null, event.num);
                        event.handle(@src(), area);
                    } else if (self.box_origin) |origin| {
                        if (boxTravelled(origin, mouse.p)) {
                            self.boxSelect(view, rect, origin, mouse.p);
                        } else if (scenePoint(viewport, self.bar_rect, mouse.p) and !ctx.text_input_active) {
                            // A Ctrl-click is still a selection toggle.
                            // The candidate marquee must not swallow it.
                            self.handleClick(ctx, rect, mouse.p, mouse.mod);
                        }
                        self.box_origin = null;
                        event.handle(@src(), area);
                    } else if (self.click_press_pos) |start| {
                        // A click (not a drag): the release landed within
                        // `inspect_drawer.click_slop` of the press, still
                        // inside the viewport, and no text entry has the
                        // keyboard.
                        const dx = mouse.p.x - start.x;
                        const dy = mouse.p.y - start.y;
                        const slop = inspect_drawer.click_slop;
                        if (dx * dx + dy * dy <= slop * slop and scenePoint(viewport, self.bar_rect, mouse.p) and !ctx.text_input_active) {
                            self.handleClick(ctx, rect, mouse.p, mouse.mod);
                        }
                    }
                    self.click_press_pos = null;
                },
                .middle => if (self.panning) {
                    self.panning = false;
                    dvui.captureMouse(null, event.num);
                    event.handle(@src(), area);
                },
                .right => if (self.looking) {
                    self.looking = false;
                    dvui.captureMouse(null, event.num);
                    event.handle(@src(), area);
                    ctx.window.setRelativeMouse(false);
                },
                else => {},
            },
            // dvui's `.motion` carries the DELTA, which is exactly what an
            // orbit and a pan want; the gizmo and the box want the absolute
            // position and take it from `.position` below.
            .motion => |delta| {
                if (self.orbiting) {
                    self.scene.editor_camera.orbit(delta.x, delta.y, self.orbit_pivot);
                    event.handle(@src(), area);
                } else if (self.panning) {
                    self.scene.editor_camera.panScreen(delta.x, delta.y, view.worldPerPixel(self.selectionPivot()));
                    event.handle(@src(), area);
                }
            },
            .position => {
                self.snapping = shortcuts.primaryHeld(mouse.mod);
                if (self.screen_drag != null) {
                    self.applyScreenDrag(.{ local_x, local_y });
                    dvui.cursorSet(.crosshair);
                } else if (self.gizmo.isDragging()) {
                    self.applyGizmoDrag(view, local_x, local_y);
                } else if (self.box_origin != null) {
                    self.box_current = mouse.p;
                } else if (frame) |live| {
                    if (scenePoint(viewport, self.bar_rect, mouse.p)) self.gizmo.updateHover(live, view, local_x, local_y);
                }
                // **The pointer says whether a grab will land.** The
                // handle lights up too, but a colour change on a thin
                // shaft is easy to miss and the hit area is wider than
                // the shaft on purpose (`gizmo.pick_slop_px`): a grab
                // 30 px off the arrow did nothing, silently, for a whole
                // gate run. The cursor is what covers the air around it.
                if (self.gizmo.isDragging() or self.gizmo.hover != null) dvui.cursorSet(.crosshair);
            },
            .wheel_y => |ticks| if (scenePoint(viewport, self.bar_rect, mouse.p) and !event.handled) {
                self.handleWheel(view, ticks / dvui.scroll_speed, local_x, local_y);
                event.handle(@src(), area);
            },
            else => {},
        }
    }

    if (!ctx.settle_pass) return;

    // **Who owns the keyboard.** Typing in the chat takes it, and it used
    // to need a click on the picture to give it back: shortcuts went silent
    // for as long as the composer kept focus, with no sign that they had.
    // Moving the pointer back over the picture is enough when the composer
    // is EMPTY — someone who typed nothing is not writing a message — and a
    // composer with text in it keeps focus, because they are.
    // ⚠ Only when the pointer MOVES onto the picture: a pointer merely
    // resting there took the keyboard away from every text field a
    // keyboard walked into (Tab to the drawer's name field, and the next
    // frame it had no focus) — Phase 16's walk found it.
    if (ctx.text_input_active and ctx.composer_empty and
        pointerMovedOnto(viewport, self.bar_rect))
    {
        dvui.focusWidget(null, null, null);
    }

    if (self.looking) {
        dvui.captureMouseMaintain(.{ .id = area.id, .rect = rect, .subwindow_id = dvui.subwindowCurrentId() });
        const relative = sdl3.mouse.getRelativeState();
        self.scene.editor_camera.look(relative[1], relative[2]);
        dvui.cursorSet(.hidden);
    }
    if (self.orbiting or self.panning or self.gizmo.isDragging()) {
        dvui.captureMouseMaintain(.{ .id = area.id, .rect = rect, .subwindow_id = dvui.subwindowCurrentId() });
    }

    // The preview owns the keyboard while the pointer is over it (or a look
    // drag is under way) and the composer is not taking text, so one pane
    // owns the keys at a time.
    // …or while the picture itself has the keyboard (a tab stop, for the
    // person without a pointer).
    // …or while the game plays and has the keys (`gameHasKeys`): then the
    // pointer can be anywhere.
    const owns_keys = (self.hovered or self.looking or self.picture_focused or game_keys) and !ctx.text_input_active;

    if (owns_keys) {
        self.handleKeys(ctx, area);
    } else if (keyboard_focus.inFloatingPanel() and !ctx.text_input_active) {
        // The keyboard is in the drawer or a sheet, and the pointer is
        // wherever it is: Esc still closes the thing the keyboard is in.
        self.handleEscape(area);
    }

    // Who inside the preview gets them: the running scene, or the fly
    // camera. WASD flies only while the right button is held — the
    // right-drag convention every 3D editor uses, and what frees `W`/`E`/
    // `R`/`Q` to be the gizmo's mode keys.
    const flying = owns_keys and self.looking;
    if (flying) {
        const keys = sdl3.keyboard.getState();
        const fwd = keyAxis(keys, .w, .s);
        const strafe = keyAxis(keys, .d, .a);
        const rise = keyAxis(keys, .e, .q);
        const boost: f32 = if (keyDown(keys, .left_shift) or keyDown(keys, .right_shift)) FlyCamera.boost_factor else 1.0;
        if (fwd != 0 or strafe != 0 or rise != 0) {
            const speed = FlyCamera.move_speed * boost * self.scene.editor_camera.speed_scale;
            self.scene.editor_camera.moveLocal(fwd, strafe, rise, speed * ctx.dt);
        }
    }
    // A chord is EDITOR input, not game input: Ctrl+S must not also make
    // the player crouch, and Ctrl+Shift+R must not put itself into the
    // recording it just started (it did — three junk rows at frame 0).
    // Shift alone is deliberately not a chord: games sprint with it.
    // A recording that is watched has its own input, and nobody else's.
    self.game_steps = session.stepsDue(ctx.game_seconds);
    self.feedScriptInput(game_keys and !flying and !chordHeld() and self.scene.session.watching == null);
    // The recording is written from the keys the scene was just fed, and
    // BEFORE `game.runEditor` ticks the session — the same place in the
    // frame `zigame run --record` writes them, so a row lands on the frame
    // the input was meant for in both hosts.
    self.recorder.note(self.scene.session, &self.held_keys, &self.other_players);
    if (owns_keys) consumeKeyEvents(area);
}

/// **One selection, two holders.** The editor's (`context.Selection`, what
/// the picture, the tree and the drawer edit) and the session's (what
/// `select`, `get_selection` and `zigame://selection` answer) are kept in
/// step here, both ways, in every play state — "the mouse and the agent see
/// the same thing". They were never connected:
/// the live drive's `get_selection` answered empty with a platform plainly
/// selected (2026-09-24).
///
/// The person's change wins a tie: if the editor's set moved since the
/// last agreement it is written to the session through `select` (the
/// agent's own door, so it is validated the same way); otherwise, if the
/// session's revision moved, somebody else selected and the editor shows
/// it. Called twice in the settle pass — at the top, so an agent's
/// selection is drawn this frame, and at the end, after the frame's input.
pub fn syncSelection(self: *PreviewPane) void {
    const session = self.scene.session;
    const mine = &self.drawer.state.selection;
    mine.validate(&session.world);
    if (!sameSelection(mine, &self.selection_synced)) {
        session.ops().select(.{ .entities = mine.slice(), .primary = mine.primary() }) catch |err| {
            log.warn("selection: the session refused it ({s})", .{@errorName(err)});
        };
    } else if (session.selection_revision != self.session_selection_revision) {
        const theirs = session.ops().getSelection(self.allocator) catch |err| {
            log.warn("selection: could not read the session's ({s})", .{@errorName(err)});
            return;
        };
        defer Session.freeSelection(self.allocator, theirs);
        mine.clear();
        mine.addMany(theirs.entities);
        if (theirs.primary) |primary| {
            if (mine.indexOf(primary)) |index| mine.primary_index = index;
        }
    }
    self.selection_synced = mine.*;
    self.session_selection_revision = session.selection_revision;
}

pub fn sameSelection(left: *const context_mod.Selection, right: *const context_mod.Selection) bool {
    return left.primary() == right.primary() and std.mem.eql(api.Entity, left.slice(), right.slice());
}

/// **The picture is the game's**: a screen that captures input (pause,
/// title, game over, a slot picker) is shown and the game is playing or
/// paused from the tool bar. Then a press on the picture belongs to the
/// screen, and the gizmo and the selection outline are not drawn over it.
/// A HUD takes no input, so
/// it leaves the picture the editor's.
pub fn pictureBelongsToGame(self: *const PreviewPane) bool {
    const session = self.scene.session;
    return session.play_state != .stopped and session.screens.capturesInput();
}

/// End whatever pointer gesture a game screen interrupted: a gizmo drag is
/// CANCELLED (what Esc does — the Esc that paused would have), a pending
/// click or box select is dropped, and the camera lets go.
pub fn endPictureGestures(self: *PreviewPane, ctx: *Context) void {
    if (self.gizmo.isDragging()) self.cancelGizmoDrag();
    self.gizmo.hover = null;
    self.box_origin = null;
    self.click_press_pos = null;
    self.orbiting = false;
    self.panning = false;
    if (self.looking) {
        self.looking = false;
        ctx.window.setRelativeMouse(false);
    }
}

/// The wheel: fly speed while a look-drag is held, zoom in an orthographic
/// (2D) view, and otherwise a dolly along the ray through the pointer — so
/// it moves toward what is under the cursor, not toward the screen centre.
pub fn handleWheel(self: *PreviewPane, view: gizmo_mod.View, ticks: f32, pixel_x: f32, pixel_y: f32) void {
    if (self.looking) return self.scene.editor_camera.nudgeSpeed(ticks);
    const ray = view.ray(pixel_x, pixel_y);
    if (self.scene.editor_camera.mode == .orthographic) {
        // In an orthographic view the ray's origin IS the point under the
        // pointer (every ray is parallel), which is what zoom needs.
        self.scene.editor_camera.zoomAt(ray.origin, ticks);
        return;
    }
    self.scene.editor_camera.dollyAlong(ray.direction, ticks);
}

/// Every key the 3D view answers, dispatched through the one table in
/// `editor/shortcuts.zig`. Esc is handled here rather than in the table
/// because it is a stack — cancel the drag, close the sheet, close the
/// drawer, clear the selection — not a single action.
/// `Home` and `End`, taken at the top of the frame (`shortcuts.early`).
/// The gate is the same one `handleKeys` uses, minus `self.looking` (a
/// look-drag is a camera gesture, and neither key is a fly key).
pub fn claimEarlyKeys(self: *PreviewPane, ctx: *Context, area: *dvui.WidgetData) void {
    // Input capture and Settings controls get Home/End before the scene.
    if (self.input.open or self.settings_sheet.open) return;
    if (ctx.text_input_active or !(self.hovered or self.looking or self.picture_focused)) return;
    // ⚠ **The drawer floats OVER the picture's right edge**, so "the
    // pointer is over the preview" is true inside the inspector too — and
    // these two keys are claimed before any widget draws, so the drawer
    // never got a chance at them. `End` over the property panel dropped the
    // selected entity onto the floor instead of scrolling the panel to its
    // last card; the live drive read the answer in the status strip,
    // "Already resting on the surface below" (2026-09-05). The 3-D view's
    // keys belong to the 3-D view — the same rect picking, the camera and
    // the wheel are already scoped to (`viewportRect`).
    if (!self.looking and !self.picture_focused) {
        const scene_rect = self.viewport_rect orelse return;
        if (!scene_rect.contains(dvui.currentWindow().mouse_pt)) return;
    }
    for (dvui.events()) |*event| {
        if (event.evt != .key or event.handled) continue;
        const key = event.evt.key;
        if (key.action != .down) continue;
        const action = shortcuts.earlyClaim(key.code, key.mod) orelse continue;
        // Home and End are the picture's: nothing, while a game screen
        // has it (`shortcuts.actsOnThePicture`).
        if (self.pictureBelongsToGame() and shortcuts.actsOnThePicture(action)) {
            event.handle(@src(), area);
            continue;
        }
        self.runShortcut(ctx, action);
        event.handle(@src(), area);
    }
}

pub fn handleKeys(self: *PreviewPane, ctx: *Context, area: *dvui.WidgetData) void {
    for (dvui.events()) |*event| {
        if (event.evt != .key or event.handled) continue;
        const key = event.evt.key;
        if (key.action != .down) continue;
        if (key.code == .escape) {
            if (self.escapeStack(event.num)) event.handle(@src(), area);
            continue;
        }
        // While flying, W A S D E Q belong to the camera.
        if (self.looking) continue;
        const action = shortcuts.lookup(key.code, key.mod) orelse continue;
        // **Keys follow the clicks' rule.** While a capturing game screen
        // owns the picture, the rows that edit the selection or the view
        // (the gizmo modes, F/Home, End, Delete, Ctrl+D, Ctrl+A) do
        // nothing: the handles are hidden, and Delete must not remove a
        // selection nobody can see. The key is still consumed — it is the
        // game's, or no one's.
        if (self.pictureBelongsToGame() and shortcuts.actsOnThePicture(action)) {
            event.handle(@src(), area);
            continue;
        }
        self.runShortcut(ctx, action);
        event.handle(@src(), area);
    }
}

/// **Esc is a stack**: cancel the screen or gizmo drag, then close the
/// menu or sheet on top, then the drawer, then clear the selection.
/// Answers true when it took the key.
pub fn escapeStack(self: *PreviewPane, event_num: u16) bool {
    if (self.screen_drag) |drag| {
        _ = self.writeScreenBox(drag.entity, drag.kind, drag.box);
        self.screen_drag = null;
        dvui.captureMouse(null, event_num);
    } else if (self.gizmo.isDragging()) {
        self.cancelGizmoDrag();
    } else if (preview_copies.placingFor(self) != null) {
        self.drawer.placing_copies = null;
    } else if (self.show_time_menu) {
        self.show_time_menu = false;
    } else if (self.show_overflow) {
        // The words of a search go before the list they were typed over.
        if (!self.overflow_search.clear()) self.show_overflow = false;
    } else if (self.show_shortcuts) {
        if (!self.shortcut_search.clear()) self.show_shortcuts = false;
    } else if (self.show_snapshots) {
        if (!self.snapshot_search.clear()) self.show_snapshots = false;
    } else if (self.show_debug_menu) {
        if (!self.debug_search.clear()) self.show_debug_menu = false;
    } else if (self.show_help_menu) {
        self.show_help_menu = false;
    } else if (self.scene.session.watching != null) {
        self.stopPlay();
    } else if (self.recording_notice.open) {
        self.recording_notice.open = false;
    } else if (!self.drawer.state.escape()) {
        // Last: a lane view's open menu, then the grid back.
        const views = self.lane_views orelse return false;
        if (!views.escape()) return false;
    }
    return true;
}

/// Esc alone, for the frame the keyboard is in a floating panel and the
/// pointer is not over the picture (so nothing else of `handleKeys` runs:
/// `W` typed with a sheet's button focused must not switch the gizmo).
pub fn handleEscape(self: *PreviewPane, area: *dvui.WidgetData) void {
    for (dvui.events()) |*event| {
        if (event.evt != .key or event.handled) continue;
        const key = event.evt.key;
        if (key.action != .down or key.code != .escape) continue;
        if (self.escapeStack(event.num)) event.handle(@src(), area);
    }
}

/// Whether a pointer MOTION this frame ends over the scene (the picture
/// or its bar) — the moment "the person turned to the picture", as
/// opposed to a pointer that has been resting there all along.
///
/// ⚠ A position EVENT is not a move: dvui injects one at the resting
/// pointer whenever something asks for a refresh, which is every frame a
/// scroll animates — `mouseTotalMotion` is what says it actually moved.
pub fn pointerMovedOnto(viewport: dvui.Rect.Physical, bar: ?dvui.Rect.Physical) bool {
    if (!dvui.mouseTotalMotion().nonZero()) return false;
    for (dvui.events()) |*event| {
        if (event.evt != .mouse or event.evt.mouse.action != .position) continue;
        if (overAnotherWindow(event.evt.mouse)) continue;
        if (scenePoint(viewport, bar, event.evt.mouse.p)) return true;
    }
    return false;
}

/// The 3D viewport, minus the drawer's current on-screen footprint
/// (`InspectDrawer.coverWidth` is logical pixels; physical pixels here).
pub fn viewportRect(self: *const PreviewPane, rect: dvui.Rect.Physical) dvui.Rect.Physical {
    const drawer_width = self.drawer.coverWidth() * dvui.windowNaturalScale();
    return .{ .x = rect.x, .y = rect.y, .w = @max(0, rect.w - drawer_width), .h = rect.h };
}

/// A qualifying left click: pick under the pointer (`inspect_drawer.pick`)
/// and update the selection. **Shift** adds to the selection, **Ctrl**
/// toggles; a plain click replaces it. A second plain click on the same
/// entity within `inspect_drawer.double_click_seconds`/`double_click_slop`
/// also opens the drawer; a click that hits nothing clears the selection
/// (unless a modifier is held, where "nothing" means "leave the set alone").
/// While copies are placed by hand, it places one (`preview_copies.zig`).
pub fn handleClick(self: *PreviewPane, ctx: *Context, rect: dvui.Rect.Physical, pos: dvui.Point.Physical, mod: dvui.enums.Mod) void {
    if (preview_copies.placingFor(self)) |entity| return preview_copies.click(self, entity, rect, pos, mod.shift());
    const picked = self.pickEntityAt(rect, pos);
    const entity = picked orelse {
        if (!mod.shift() and !shortcuts.primaryHeld(mod)) self.drawer.state.select(null);
        self.last_click_time = -1000;
        self.last_click_entity = null;
        return;
    };
    if (mod.shift()) {
        self.drawer.state.addSelected(entity);
        self.last_click_time = -1000;
        self.last_click_entity = null;
        return;
    }
    if (shortcuts.primaryHeld(mod)) {
        self.drawer.state.toggleSelected(entity);
        self.last_click_time = -1000;
        self.last_click_entity = null;
        return;
    }
    const dx = pos.x - self.last_click_pos.x;
    const dy = pos.y - self.last_click_pos.y;
    const slop = inspect_drawer.double_click_slop;
    const close = dx * dx + dy * dy <= slop * slop;
    const is_double = self.last_click_entity != null and self.last_click_entity.? == entity and
        close and (ctx.now - self.last_click_time) <= inspect_drawer.double_click_seconds;
    if (is_double) {
        self.drawer.state.selectAndOpen(entity);
        // A third click starts a fresh pair, not a triple click.
        self.last_click_time = -1000;
    } else {
        self.drawer.state.select(entity);
        self.last_click_time = ctx.now;
    }
    self.last_click_pos = pos;
    self.last_click_entity = entity;
}

/// The entity under `pos` (physical pixels, within `rect`): a camera ray
/// through the active camera (`preview_scene.PreviewScene.cameraMatrices`)
/// tested against `inspect_drawer.pick`. `rect` is the full pane (the
/// render target's actual aspect), not the narrower `viewportRect`.
pub fn pickEntityAt(self: *PreviewPane, rect: dvui.Rect.Physical, pos: dvui.Point.Physical) ?api.Entity {
    if (rect.w <= 1 or rect.h <= 1) return null;
    if (self.screen_nodes.items.len > 0) return screen_edit.pick(self.screen_nodes.items, .{ pos.x - rect.x, pos.y - rect.y });
    const matrices = self.scene.cameraMatrices(rect.w / rect.h);
    const ray = inspect_drawer.rayThroughPixel(matrices.view, matrices.proj, rect.w, rect.h, pos.x - rect.x, pos.y - rect.y);
    return inspect_drawer.pick(&self.scene.session.world, ray);
}

/// **Who the person last turned to, while the game plays.** Play starting
/// hands the game the keyboard; a press anywhere else (the chat, the
/// drawer, a sheet) takes it back for the editor, and a press on the
/// picture hands it to the game again, the way a game in a web page has
/// the keys after a click on it. A press on the tool bar changes nothing:
/// Pause and Speed are about the game.
fn noteGameFocus(self: *PreviewPane, viewport: dvui.Rect.Physical) void {
    const playing = self.scene.session.play_state == .playing;
    defer self.was_playing = playing;
    if (!playing) {
        self.game_focused = false;
        return;
    }
    if (!self.was_playing) self.game_focused = true;
    for (dvui.events()) |*event| {
        if (event.evt != .mouse or event.evt.mouse.action != .press) continue;
        const point = event.evt.mouse.p;
        if (self.bar_rect) |bar| if (bar.contains(point)) continue;
        self.game_focused = self.pointer_lock.locked or (!event.handled and !overAnotherWindow(event.evt.mouse) and scenePoint(viewport, self.bar_rect, point));
    }
}

/// The game has the keyboard: it plays, the person turned to it last
/// (`noteGameFocus`), and no text field is taking text.
pub fn gameHasKeys(self: *const PreviewPane, ctx: *const Context) bool {
    return self.scene.session.play_state == .playing and self.game_focused and !ctx.text_input_active;
}

/// **The pointer lock** (`pointer_lock.zig`): a game that asked for the
/// mouse (`zigame.input.set_cursor_locked(true)`) gets it from a click on
/// the playing picture, and gives it back on Esc, a lost window focus, Stop
/// or Pause, or a screen that captures input. The Esc that releases it is
/// used up here, before the game or the Esc stack can see it.
fn stepPointerLock(self: *PreviewPane, ctx: *Context, area: *dvui.WidgetData, rect: dvui.Rect.Physical, viewport: dvui.Rect.Physical) void {
    const session = self.scene.session;
    const wanted = session.play_state == .playing and session.cursor_locked and !session.screens.wantsCursor();
    var clicked: ?u16 = null;
    var escape: ?*dvui.Event = null;
    for (dvui.events()) |*event| {
        if (event.handled) continue;
        switch (event.evt) {
            .mouse => |mouse| {
                if (mouse.action == .press and clicked == null and !overAnotherWindow(mouse) and scenePoint(viewport, self.bar_rect, mouse.p)) clicked = event.num;
            },
            .key => |key| {
                if (key.action == .down and key.code == .escape and escape == null) escape = event;
            },
            else => {},
        }
    }
    // The window is asked only when it matters: a headless frame has none.
    const asks = self.pointer_lock.locked or (wanted and clicked != null);
    const change = self.pointer_lock.step(.{
        .wanted = wanted,
        .window_focused = asks and lockWindowFocused(self, ctx),
        .clicked_picture = clicked != null,
        .escape = escape != null,
    });
    switch (change) {
        .none => {},
        .lock => {
            setPointerRelative(self, ctx, true);
            // Every press is the game's while it holds the pointer, wherever
            // the hidden pointer is: the chat does not see them.
            dvui.captureMouse(area, clicked.?);
            // The motion from before the lock is not the game's.
            _ = relativeMotion(self);
            self.game_look = .{};
        },
        .release => {
            setPointerRelative(self, ctx, false);
            if (dvui.captured(area.id)) dvui.captureMouse(null, 0);
        },
        .release_on_escape => {
            setPointerRelative(self, ctx, false);
            if (dvui.captured(area.id)) dvui.captureMouse(null, escape.?.num);
            escape.?.handle(@src(), area);
            self.escape_swallowed = true;
        },
    }
    if (self.pointer_lock.locked) {
        dvui.captureMouseMaintain(.{ .id = area.id, .rect = rect, .subwindow_id = dvui.subwindowCurrentId() });
        dvui.cursorSet(.hidden);
    }
}

/// Whether the editor's window has the keyboard focus (a test's probe, when
/// it set one: a headless frame has no window).
fn lockWindowFocused(self: *PreviewPane, ctx: *Context) bool {
    if (self.lock_probe) |probe| return probe.window_focused;
    return ctx.window.isFocused();
}

/// Hide the pointer and report relative motion, or give it back.
fn setPointerRelative(self: *PreviewPane, ctx: *Context, on: bool) void {
    if (self.lock_probe) |probe| {
        probe.relative = on;
        return;
    }
    ctx.window.setRelativeMouse(on);
}

/// The mouse's motion since the last call, in window units.
fn relativeMotion(self: *PreviewPane) [2]f32 {
    if (self.lock_probe) |probe| {
        const motion = probe.motion;
        probe.motion = .{ 0, 0 };
        return motion;
    }
    const rel = sdl3.mouse.getRelativeState();
    return .{ rel[1], rel[2] };
}

/// Take `name` out of a held set, keeping the order of the rest.
fn dropKey(held: *input_map.HostInput, name: []const u8) void {
    var index: usize = 0;
    while (index < held.count) {
        if (!std.ascii.eqlIgnoreCase(held.get(index), name)) {
            index += 1;
            continue;
        }
        var next = index;
        while (next + 1 < held.count) : (next += 1) {
            held.names[next] = held.names[next + 1];
            held.lens[next] = held.lens[next + 1];
        }
        held.count -= 1;
    }
}

/// **"Esc releases the mouse"**, on a glass pill at the top of the picture
/// while a game holds the pointer: the one way out, said where the eye is.
pub fn drawLockHint(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    // It fades in and out (docs/EDITOR.md → "Motion"), dropping from the top
    // edge it hangs under.
    const shown = editor_motion.present("lock_hint", self.pointer_lock.locked, .menu) orelse return;
    const fade = ds.appear(shown);
    defer fade.end();
    const theme = ds.tokens.current;
    const scale = dvui.windowNaturalScale();
    const text = "Esc releases the mouse";
    const width = preview_pane.pillWidth(text, false, true, scale) + 2 * theme.space_md;
    const height = layout.control_height + 2 * theme.space_2xs;
    var panel = ds.glass(@src())
        .rect(.{
            .x = layout.snap(free.x + (free.w - width) / 2),
            .y = layout.snap(free.y + theme.space_md - ds.anim.Appear.offset(shown.phase) / 2),
            .w = width,
            .h = height,
        })
        .scene(scene)
        .tag(preview_pane.lock_hint_tag)
        .padding(layout.snap(theme.space_2xs))
        .radius(height / 2)
        .draw();
    defer panel.deinit();
    _ = ds.pill(@src(), text).tone(.neutral).icon("lock_hint", ds.icons.mouse_pointer).draw();
}

/// Keyboard → the running scene's scripts (`zigame.input`). Fed only while
/// the preview owns the keys *and* the session is playing; anything else —
/// Stop, Pause, a camera drag, the pointer leaving the pane, the composer
/// taking focus — releases every key the feed reported, so nothing sticks.
///
/// The keys are polled rather than read from the event list because dvui's
/// SDL backend drains the events before the panes run (`runtime/sdl_keys.zig`).
/// `held_keys` is left holding **exactly what the scene was fed** this
/// frame — the empty set when the preview is not feeding it — because the
/// recorder writes down that set, not the keyboard: a `.replay` has to
/// reproduce the game's input, and a key pressed while the composer had
/// focus never reached the game at all.
pub fn feedScriptInput(self: *PreviewPane, owns_keys: bool) void {
    const session = self.scene.session;
    const active = owns_keys and session.play_state == .playing;
    self.other_players.clear();
    if (!active) {
        self.held_keys.clear();
        // A controller pulled out while the chat has the keys still leaves.
        if (session.play_state == .playing) sdl_keys.syncControllers(&session.controllers);
    } else if (self.device_input) |held| {
        self.held_keys = held.*;
        if (self.device_others) |held_by| self.other_players.held = held_by.*;
    } else {
        sdl_keys.collectPlayers(.{
            .controllers = &session.controllers,
            .first = &self.held_keys,
            .others = &self.other_players,
            .match = session.matchPlayer() != null,
        });
    }
    if (active) {
        // The Esc that released a pointer lock is held a few frames more:
        // it stays out of the game until it comes up (`stepPointerLock`).
        if (self.escape_swallowed) {
            if (self.held_keys.contains("Escape")) dropKey(&self.held_keys, "Escape") else self.escape_swallowed = false;
        }
        for (0..self.game_taps.count) |index| self.held_keys.add(self.game_taps.get(index));
        for (0..self.game_taps.axis_count) |index| {
            const entry = self.game_taps.axes[index];
            self.held_keys.setAxis(entry.slice(), entry.value);
        }
        if (self.content_rect) |rect| {
            const point = dvui.currentWindow().mouse_pt;
            // Locked, the pointer is the game's wherever it was left, and
            // has no position worth reporting: only its buttons and motion.
            const locked = self.pointer_lock.locked;
            if (locked or scenePoint(self.viewportRect(rect), self.bar_rect, point)) {
                const mouse = sdl3.mouse.getState()[0];
                const buttons = [3]bool{ mouse.left, mouse.right, mouse.middle };
                if (locked) {
                    for (buttons, input_map.mouse_button_names) |down, name| if (down) self.held_keys.add(name);
                } else self.held_keys.pointer(point.x - rect.x, point.y - rect.y, buttons);
                // Forward relative mouse look axes (`mousedx`/`mousedy`) into editor play preview
                // when the editor fly-camera isn't actively right-drag looking.
                if (!self.looking and !self.orbiting and !self.panning) {
                    self.game_look.into(&self.held_keys, relativeMotion(self), self.game_steps, session.even_look);
                }
            }
        }
        // The keys to the keyboard's seat (the join screen); the pointer stays player 1's.
        (local_players.Frame{ .controllers = &session.controllers, .first = &self.held_keys, .others = &self.other_players, .match = session.matchPlayer() != null }).finish();
    }
    const snapshot = session.scriptInput() orelse return;
    if (active) self.key_feed.apply(snapshot, &self.held_keys) else self.key_feed.release(snapshot);
    self.other_players.apply(session);
}

/// Mark this frame's key events handled so the keys driving the scene do not
/// also type into the chat composer or trip a dvui keybind.
///
/// ⚠ **Except Tab and Shift+Tab**, which dvui turns into "next control" at
/// the end of the frame: consumed here, a pointer merely resting over the
/// picture froze keyboard navigation for the whole window (Phase 16's walk).
/// A game still sees Tab — it reads the held keys from the device.
pub fn consumeKeyEvents(area: *dvui.WidgetData) void {
    for (dvui.events()) |*event| {
        if (event.evt != .key or event.handled) continue;
        if (event.evt.key.code == .tab) continue;
        event.handle(@src(), area);
    }
}

/// True while Ctrl or Alt is down: what tells a shortcut from a game key.
pub fn chordHeld() bool {
    const keys = sdl3.keyboard.getState();
    return keyDown(keys, .left_ctrl) or keyDown(keys, .right_ctrl) or
        keyDown(keys, .left_alt) or keyDown(keys, .right_alt);
}

pub fn keyDown(keys: []const bool, code: sdl3.Scancode) bool {
    const index: usize = @intCast(@backingInt(code));
    return index < keys.len and keys[index];
}

pub fn keyAxis(keys: []const bool, positive: sdl3.Scancode, negative: sdl3.Scancode) f32 {
    var axis: f32 = 0;
    if (keyDown(keys, positive)) axis += 1;
    if (keyDown(keys, negative)) axis -= 1;
    return axis;
}

/// Everything whose projected centre falls inside the box replaces the
/// selection. Ground planes are skipped: a box over the level would
/// otherwise always catch the floor, which is never what was meant (the
/// same rule picking uses — `inspect_drawer.pick`).
pub fn boxSelect(self: *PreviewPane, view: gizmo_mod.View, rect: dvui.Rect.Physical, from: dvui.Point.Physical, to: dvui.Point.Physical) void {
    const left = @min(from.x, to.x) - rect.x;
    const right = @max(from.x, to.x) - rect.x;
    const top = @min(from.y, to.y) - rect.y;
    const bottom = @max(from.y, to.y) - rect.y;

    // A box with no area selects nothing, and "nothing" must not mean
    // "clear what was selected": the press that made it was a click.
    if (right - left < 1 or bottom - top < 1) return;
    const world = &self.scene.session.world;
    const selection = &self.drawer.state.selection;
    selection.clear();
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        const sphere = inspect_drawer.entitySphere(world, entity) orelse continue;
        if (sphere.ground) continue;
        const point = view.project(sphere.center) orelse continue;
        if (point.x < left or point.x > right or point.y < top or point.y > bottom) continue;
        selection.add(entity);
    }
    // `add` makes the newest one primary; for a box the FIRST one read is
    // the more useful primary (it is the one the drawer will show).
    if (!selection.isEmpty()) selection.primary_index = 0;
    if (selection.isEmpty()) return self.setNotice("The box caught nothing");
    var buffer: [notice_bytes]u8 = undefined;
    self.setNotice(std.fmt.bufPrint(&buffer, "Selected {d}", .{selection.count()}) catch "Selected");
}

/// The box-select rectangle, drawn over the picture while the drag is on.
pub fn drawBoxSelect(self: *PreviewPane) void {
    const origin = self.box_origin orelse return;
    // Not before the pointer has travelled: a Ctrl+click that MISSES a
    // gizmo handle is still a click, and flashing a marquee under it (then
    // clearing the selection) is the whole of "it silently deselected
    // everything" from the gate run.
    if (!boxTravelled(origin, self.box_current)) return;
    const theme = ds.tokens.current;
    const box: dvui.Rect.Physical = .{
        .x = @min(origin.x, self.box_current.x),
        .y = @min(origin.y, self.box_current.y),
        .w = @abs(self.box_current.x - origin.x),
        .h = @abs(self.box_current.y - origin.y),
    };
    // Translucent on purpose: the marquee is drawn over the rendered scene
    // and an opaque fill would hide what it is selecting.
    box.fill(dvui.CornerRect.Physical.round(2), .{ .color = .{ .color = theme_dvui.overlayAccent(0.12) } });
    box.stroke(dvui.CornerRect.Physical.round(2), .{
        .thickness = 1,
        .color = .{ .color = theme.accent },
        .closed = true,
    });
}

pub fn runShortcut(self: *PreviewPane, ctx: *Context, action: shortcuts.Action) void {
    switch (action) {
        .gizmo_translate => self.setGizmoMode(.translate, "Move"),
        .gizmo_rotate => self.setGizmoMode(.rotate, "Rotate"),
        .gizmo_scale => self.setGizmoMode(.scale, "Scale"),
        .gizmo_none => self.setGizmoMode(.none, "Handles off"),
        .toggle_space => {
            self.gizmo.toggleSpace();
            self.setNotice(if (self.gizmo.space == .local) "Local axes" else "World axes");
        },
        .toggle_drawer => self.drawer.state.toggle(),
        .frame_selection => self.frameSelection(),
        .frame_scene => self.frameScene(),
        .drop_to_surface => self.dropSelection(),
        .select_all => self.selectAllPickable(),
        .duplicate => self.duplicateSelection(),
        .delete => self.deleteSelection(ctx),
        .add_entity => self.drawer.openPalette(),
        .save_scene => self.saveScene(),
        .undo => self.undo(),
        .redo => self.redo(),
        .show_shortcuts => self.toggleShortcuts(),
        .toggle_record => self.toggleRecord(),
        .toggle_perf_overlay => self.perf_overlay.toggle(),
        .snapshot => self.openSnapshotField(),
        .toggle_photo_mode => self.togglePhotoMode(),
        .toggle_settings => self.toggleSettings(),
        .photo_capture => self.photoCapture(),
        // `.window` rows: `window_keys.claim` runs these before any widget
        // draws; they are here too so the switch stays the one list.
        .play_pause => self.togglePlay(),
        .stop_play => self.stopPlay(),
        .step_frame => self.stepFrame(),
        .slower => self.setSpeed(time_controls.slower(self.scene.session.time_scale)),
        .faster => self.setSpeed(time_controls.faster(self.scene.session.time_scale)),
        .play_from_here => self.playFromHere(),
        .restart_checkpoint => self.restartFromCheckpoint(),
        .toggle_logs => self.toggleLogs(),
        // The digit is the slot, and only `window_keys.claim` has the key.
        .command_line, .recall_camera, .save_camera, .next_panel, .previous_panel, .agent_picker => {},
        // The lane views take theirs before the picture (`LaneViews.handleKeys`);
        // without lanes they do nothing.
        .view_main, .view_lane, .view_next, .view_previous, .view_maximise => {},
    }
}
