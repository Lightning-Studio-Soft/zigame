// Typing into a game's text field on a page (docs/WEB.md -> "Typing"). The engine draws the
// field, its caret and what is chosen in it (src/ui/field_layout.zig); what makes text of the
// keys is the browser, and it does that only for an element of the page. So while the game says a
// field is typed in (`typing` in `zigame_web_ui`'s document) an invisible <textarea> has the
// keyboard, laid where the caret is: input methods show their list there, a phone brings up its
// keyboard, and copy, cut and paste are the browser's own.
//
// What it hands over is text (`zigame_web_text`), what an input method has so far
// (`zigame_web_compose`) and, for a phone's keyboard that sends no keys, Backspace, Delete and
// Enter. Every key of a real keyboard goes to the module as it always does, and the engine does
// what an arrow or Backspace does: the textarea never holds what the field holds.

/** What the textarea always has in it, or a phone's keyboard would find nothing to take away. */
const filler = "\u200B";

/** Keys the engine edits and walks with: the browser's own answer to them is not wanted. */
const editing = new Set(["Backspace", "Delete", "Enter", "NumpadEnter", "Tab", "Escape", "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Home", "End", "PageUp", "PageDown"]);
/** With Ctrl or Cmd: all of it, one step back, one step on. C, X and V stay the browser's. */
const shortcuts = new Set(["KeyA", "KeyZ", "KeyY"]);

/** Ctrl or Cmd with a key. (AltGr says Ctrl and Alt on Windows, and types a letter.) */
const isShortcut = (event) => Boolean((event.ctrlKey || event.metaKey) && !event.altKey);

/** Frames a tap on a field waits for the game to say it is typed in. */
const patience = 20;

const encoder = new TextEncoder();
const decoder = new TextDecoder();

/**
 * Connect a module's text fields to the page. `key(code, down)` sends a key as the keyboard would.
 * Null for a module that knows no fields, or a page that can hold no element. Otherwise `isOn()`,
 * `codeOf(event)` and `isOurs(event, code)` are `connectInput`'s, `type(text)` types a text by
 * hand, `follow(frame)` takes each document that was painted, `tick()` runs once a frame, and
 * `detach()` takes it all away.
 */
export function connectTyping({ exports, canvas, document: page, key }) {
  if (typeof exports.zigame_web_text !== "function" || typeof page?.createElement !== "function" || !canvas) return null;
  const area = page.createElement("textarea");
  area.className = "zigame-typing";
  for (const [name, value] of Object.entries({
    autocomplete: "off", autocorrect: "off", autocapitalize: "off", spellcheck: "false", tabindex: "-1", rows: "1", "aria-label": "Text",
  })) area.setAttribute?.(name, value);
  // Seen by nobody, and pressed by nobody: the canvas under it has the pointer. 16 px, or a phone
  // zooms into the page when it gets the keyboard.
  Object.assign(area.style, {
    position: "absolute", left: "0px", top: "0px", width: "2em", height: "1.4em", margin: "0", padding: "0", border: "0", outline: "none",
    resize: "none", overflow: "hidden", whiteSpace: "pre", opacity: "0", pointerEvents: "none", fontSize: "16px", caretColor: "transparent",
    // A page that lets nothing be selected would let nothing be typed either (Safari).
    userSelect: "text", webkitUserSelect: "text",
  });
  canvas.insertAdjacentElement?.("afterend", area);

  /** The field that is typed in, as the game last said it: `{ caret, secret, multiline, pad }`. */
  let typing = null;
  /** The fields on the glass, as `[x, y, w, h]` of the canvas's pixels. */
  let fields = [];
  let asked = 0;
  let isComposing = false;
  const listeners = [];
  const listen = (on, type, handler) => {
    on.addEventListener(type, handler);
    listeners.push(() => on.removeEventListener(type, handler));
  };

  const put = (text) => encoder.encodeInto(text, new Uint8Array(exports.memory.buffer, exports.zigame_web_text_block() >>> 0, exports.zigame_web_text_room() >>> 0)).written;
  const type = (text) => {
    if (text) exports.zigame_web_text(put(text));
  };
  // The part an input method is choosing is the end of what it has: the browser does not say more.
  const compose = (text) => exports.zigame_web_compose(put(text), [...text].length, 0);
  const tap = (code) => {
    key(code, true);
    key(code, false);
  };
  const rest = () => {
    area.value = filler;
    area.setSelectionRange?.(1, 1);
  };
  const chosen = () => {
    const pointer = exports.zigame_web_chosen() >>> 0;
    return pointer === 0 ? "" : decoder.decode(new Uint8Array(exports.memory.buffer, pointer, exports.zigame_web_chosen_len() >>> 0));
  };
  const hasKeyboard = () => page.activeElement === area;
  /** CSS pixels for one of the canvas's. */
  const scale = () => [canvas.width > 0 ? canvas.clientWidth / canvas.width : 1, canvas.height > 0 ? canvas.clientHeight / canvas.height : 1];
  const layAt = ([x, y, , h]) => {
    const [across, down] = scale();
    area.style.left = `${canvas.offsetLeft + x * across}px`;
    area.style.top = `${canvas.offsetTop + y * down}px`;
    area.style.height = `${Math.max(h * down, 1)}px`;
  };
  const takeKeyboard = () => {
    if (hasKeyboard()) return;
    rest();
    area.focus();
  };
  const giveBack = () => {
    isComposing = false;
    if (!hasKeyboard()) return;
    if (typeof canvas.focus === "function") canvas.focus({ preventScroll: true });
    else area.blur?.();
  };

  listen(area, "compositionstart", () => {
    isComposing = true;
  });
  listen(area, "compositionupdate", (event) => compose(event.data ?? ""));
  listen(area, "compositionend", (event) => {
    isComposing = false;
    compose("");
    type(event.data ?? "");
    rest();
  });
  listen(area, "beforeinput", (event) => {
    if (isComposing || event.inputType === "insertCompositionText") return;
    event.preventDefault();
    const kind = event.inputType ?? "";
    // From a phone's keyboard: a real one's keys never come this far (`isOurs`).
    if (kind === "insertLineBreak" || kind === "insertParagraph") tap("Enter");
    else if (kind.startsWith("delete")) tap(kind.endsWith("Forward") ? "Delete" : "Backspace");
    else if (kind.startsWith("insert")) type(event.data ?? event.dataTransfer?.getData("text/plain") ?? "");
  });
  // A browser that says nothing before it changes the element: what it did is read from it.
  listen(area, "input", () => {
    if (isComposing) return;
    const text = area.value.replaceAll(filler, "");
    if (text) type(text);
    else if (!area.value.includes(filler)) tap("Backspace");
    rest();
  });
  const copy = (event) => {
    const text = chosen();
    if (!text) return;
    event.clipboardData?.setData("text/plain", text);
    event.preventDefault();
  };
  listen(area, "copy", copy);
  // The engine takes it out of the field itself, on the X that came with Ctrl.
  listen(area, "cut", copy);
  listen(area, "paste", (event) => {
    event.preventDefault();
    type(event.clipboardData?.getData("text/plain") ?? "");
  });

  // A phone brings its keyboard up only from inside a tap, before the game can say that the tap
  // was on a field: the page looks for itself, and gives it back when the game says no.
  const tapped = (event) => {
    if (event.pointerType === "mouse" || typing !== null) return;
    const rect = canvas.getBoundingClientRect();
    const [across, down] = scale();
    const x = (event.clientX - rect.left) / across;
    const y = (event.clientY - rect.top) / down;
    const field = fields.find(([left, top, wide, tall]) => x >= left && x < left + wide && y >= top && y < top + tall);
    if (!field) return;
    asked = patience;
    layAt(field);
    takeKeyboard();
  };
  listen(canvas, "pointerup", tapped);

  return {
    area,
    type,
    /** Whether the keys are a field's: what is typed must reach the browser's own element. */
    isOn: () => typing !== null,
    /**
     * Which key the module hears for `event`; "" while an input method has it. With Ctrl or Cmd it
     * is the letter written on the key (Ctrl+A where a French keyboard has A), else its place.
     */
    codeOf(event) {
      if (event.isComposing || isComposing || event.keyCode === 229) return "";
      if (isShortcut(event) && /^[a-z]$/i.test(event.key ?? "")) return `Key${event.key.toUpperCase()}`;
      return event.code;
    },
    /** Whether the engine alone answers that key. */
    isOurs(event, code) {
      if (editing.has(code)) return true;
      if (!isShortcut(event)) return false;
      // Something must be chosen in an element for a browser to copy from it.
      if (code === "KeyC" || code === "KeyX") area.setSelectionRange?.(0, filler.length);
      return shortcuts.has(code);
    },
    /** The document that was just painted. */
    follow(frame) {
      typing = frame.typing ?? null;
      // A pad types with the keyboard the game draws; keys that are real still type.
      area.inputMode = typing?.pad ? "none" : "text";
      fields = frame.widgets.filter((widget) => widget.kind === "field").map((widget) => widget.rect);
      if (typing) layAt(typing.caret);
    },
    /** Once a frame: the keyboard is where it belongs, unless the person took it elsewhere. */
    tick() {
      if (asked > 0) asked--;
      if (typing !== null) {
        asked = 0;
        const has = page.activeElement;
        if (!has || has === canvas || has === page.body) takeKeyboard();
      } else if (asked === 0) {
        giveBack();
      }
    },
    detach() {
      for (const remove of listeners.splice(0)) remove();
      giveBack();
      area.remove?.();
    },
  };
}
