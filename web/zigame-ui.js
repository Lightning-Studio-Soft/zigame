// The screens and the HUD, painted by the page (docs/WEB.md -> "The screens
// and the HUD"). Natively dvui paints them over SDL (src/gpu/hud_dvui.zig); a
// browser has neither, so the page paints the SAME lists — `zigame_web_ui()`'s
// JSON: the HUD labels, then the screens' widgets from the engine's own layout
// pass — with a 2D context on a canvas layered over the WebGPU one. Every
// rectangle comes from the engine; this file only decides how a rectangle, a line
// of text and a picture look, and it follows hud_dvui.zig rule for rule (fill,
// focus ring, label centred in a button, outline stroked with round joins,
// shadow under it, greedy word wrap, a dimmer that covers what is under it, a
// glow under words or a panel, a panel's picture, a list's rows cut off at its
// edges).

/// The design system's faces (dvui_ds `tokens.zig`: Geist), served next to the page.
export const builtinFaces = [
  { family: "zigame-sans", url: "fonts/Geist-Regular.ttf", weight: "400" },
  { family: "zigame-sans", url: "fonts/Geist-Bold.ttf", weight: "700" },
  { family: "zigame-mono", url: "fonts/GeistMono-Regular.ttf", weight: "400" },
];

/**
 * Register the design system's faces and the project's own (`project.json` ->
 * `fonts`: `{ name: path }`, the bytes already in `files`). A face that does not
 * load falls back to the browser's sans-serif, and says so once.
 *
 * Every face is made from its BYTES, the design system's fetched here: a `url()`
 * face's `load()` never settled on a second visit in Firefox 156 (no request made),
 * and the page waited for it forever (docs/WEB.md -> "Browsers").
 */
export async function loadFaces(files, { baseUrl = "", log = console.warn } = {}) {
  const pending = [];
  for (const face of builtinFaces) {
    const bytes = fetch(`${baseUrl}${face.url}`).then((response) => {
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      return response.arrayBuffer();
    });
    pending.push(bytes.then((data) => new FontFace(face.family, data, { weight: face.weight }).load()).then((loaded) => document.fonts.add(loaded))
      .catch(() => log(`[ui] ${face.url} did not load; text falls back to sans-serif`)));
  }
  const manifest = files["/game/project.json"];
  if (manifest) {
    try {
      const fonts = JSON.parse(new TextDecoder().decode(manifest)).fonts ?? {};
      for (const [name, relative] of Object.entries(fonts)) {
        const bytes = files[`/game/${relative}`];
        if (!bytes) {
          log(`[ui] project font "${name}": no ${relative}`);
          continue;
        }
        const font = new FontFace(name, bytes);
        pending.push(font.load().then((loaded) => document.fonts.add(loaded)).catch((error) => log(`[ui] project font "${name}": ${error.message}`)));
      }
    } catch (error) {
      log(`[ui] project.json: ${error.message}`);
    }
  }
  await Promise.all(pending);
}

const css = (rgba) => `rgba(${Math.round(clamp(rgba[0]) * 255)},${Math.round(clamp(rgba[1]) * 255)},${Math.round(clamp(rgba[2]) * 255)},${clamp(rgba[3])})`;
const clamp = (value) => Math.min(1, Math.max(0, Number.isFinite(value) ? value : 0));
const visible = (rgba) => rgba && rgba[3] > 0;

/** A CSS font for a label's face name (`sans`, `mono`, or a project font), size and weight. */
function fontFor(face, size, bold) {
  const family = !face || face === "sans" ? "zigame-sans" : face === "mono" ? "zigame-mono" : JSON.stringify(face);
  return `${bold ? "700" : "400"} ${Math.max(1, Math.round(size))}px ${family}, sans-serif`;
}

/**
 * A face's vertical metrics at the context's current font, the way dvui takes
 * them from FreeType (src/Font.zig): the box is ascent + descent tall and the
 * baseline sits `trunc(ascent)` below its top (Geist: 1.005 and 0.295 em).
 */
function metrics(context) {
  const probe = context.measureText("M");
  const ascent = probe.fontBoundingBoxAscent;
  const descent = probe.fontBoundingBoxDescent;
  return { height: ascent + descent, baseline: Math.trunc(ascent) };
}

function roundedRect(context, rect, radius) {
  const [x, y, w, h] = rect;
  const r = Math.max(0, Math.min(radius, w / 2, h / 2));
  context.beginPath();
  if (r === 0) context.rect(x, y, w, h);
  else context.roundRect(x, y, w, h, r);
}

function fillBox(context, rect, rgba, radius) {
  if (!visible(rgba) || rect[2] <= 0 || rect[3] <= 0) return;
  context.fillStyle = css(rgba);
  roundedRect(context, rect, radius);
  context.fill();
}

function strokeBox(context, rect, rgba, thickness, radius) {
  if (!visible(rgba) || thickness <= 0) return;
  // dvui's border is inside the box.
  const inset = thickness / 2;
  context.strokeStyle = css(rgba);
  context.lineWidth = thickness;
  roundedRect(context, [rect[0] + inset, rect[1] + inset, rect[2] - thickness, rect[3] - thickness], Math.max(0, radius - inset));
  context.stroke();
}

// ---- Buttons between the letters (docs/CONTROLS.md -> "Button prompts") ----
// A key or a button in a line is a few characters of Unicode's private range
// (src/ui/button_run.zig). The frame's `pictures` says what each of them is made
// of (src/ui/button_picture.zig), in units of the letters' height, so this page
// draws the shapes the native overlay draws (src/gpu/button_pictures.zig). A line
// with none is measured and painted as it always was.

const pictureChars = /[\uE0A0-\uE0BE][\uE0C0-\uE0DF]?[^\uE000-\uF8FF]*\uE0BF/gu;

/** A line as its words and pictures in order; null when it has no picture. */
function piecesOf(line, pictures) {
  if (!pictures || !line.includes("\uE0BF")) return null;
  const pieces = [];
  let from = 0;
  for (const found of line.matchAll(pictureChars)) {
    const picture = Object.hasOwn(pictures, found[0]) ? pictures[found[0]] : null;
    if (!picture) continue;
    if (found.index > from) pieces.push({ words: line.slice(from, found.index) });
    pieces.push({ picture });
    from = found.index + found[0].length;
  }
  if (pieces.length === 0) return null;
  if (from < line.length) pieces.push({ words: line.slice(from) });
  return pieces;
}

/** How much the letters on a picture stretch it, in units. */
function stretchOf(context, picture, size) {
  if (!picture.legend || !picture.ops.some(([kind]) => kind === "letters")) return 0;
  return Math.max(0, (context.measureText(picture.legend).width / size) * picture.letters + picture.room - picture.width);
}

/** The room a picture takes in its line, in pixels. */
const advanceOf = (context, picture, size) => (picture.width + stretchOf(context, picture, size) + 2 * picture.margin) * size;

/** How wide a line is at the context's font, which is `size` pixels. */
function measureLine(context, line, size, pictures) {
  const pieces = piecesOf(line, pictures);
  if (!pieces) return context.measureText(line).width;
  return pieces.reduce((sum, piece) => sum + (piece.picture ? advanceOf(context, piece.picture, size) : context.measureText(piece.words).width), 0);
}

/** The colours of a picture among words of `color`: what stands out on it is near black or near white. */
function inksOf(color) {
  const paper = 0.299 * color[0] + 0.587 * color[1] + 0.114 * color[2] > 0.5 ? 18 / 255 : 246 / 255;
  return { ink: color, paper: [paper, paper, Math.min(1, paper + 4 / 255), color[3]], faint: [color[0], color[1], color[2], color[3] / 2] };
}

/**
 * One picture, its corner at `left`, `top`. With `solid` its outline is filled in
 * with that colour, `grow` pixels larger, and nothing is on it: a shadow, an
 * outline and a glow are the button's, not its letters'.
 */
function paintPicture(context, picture, left, top, style, { solid = null, grow = 0 } = {}) {
  const { size } = style;
  const wider = stretchOf(context, picture, size);
  const middle = picture.width / 2;
  const px = (x) => left + (Math.abs(x - middle) < 0.001 ? x + wider / 2 : x > middle ? x + wider : x) * size;
  const py = (y) => top + y * size;
  const inks = inksOf(style.color);
  context.save();
  context.lineJoin = solid ? "round" : "miter";
  for (const [kind, tone, ...at] of picture.ops) {
    if (solid && (tone === "paper" || kind === "letters")) continue;
    context.fillStyle = css(solid ?? inks[tone]);
    context.strokeStyle = context.fillStyle;
    context.lineWidth = 2 * grow;
    context.beginPath();
    if (kind === "letters") {
      context.font = fontFor(style.face, Math.max(6, Math.round(size * picture.letters)), true);
      const { height, baseline } = metrics(context);
      const width = context.measureText(picture.legend).width;
      if (picture.legend) context.fillText(picture.legend, px(at[0]) - width / 2, py(at[1]) - height / 2 + baseline);
      continue;
    }
    if (kind === "box") {
      const [x0, y0, x1, y1, upper, lower] = at;
      const w = px(x1) - px(x0);
      const h = py(y1) - py(y0);
      const most = Math.min(w, h) / 2;
      const [up, low] = [Math.min(upper * size, most), Math.min(lower * size, most)];
      context.roundRect(px(x0), py(y0), w, h, [up, up, low, low]);
    } else {
      const [closed, thickness, points] = kind === "line" ? [at[0], at[1], at.slice(2)] : [true, 0, at];
      for (let index = 0; index + 1 < points.length; index += 2) context[index === 0 ? "moveTo" : "lineTo"](px(points[index]), py(points[index + 1]));
      if (closed) context.closePath();
      if (kind === "line") {
        context.lineWidth = Math.max(1, thickness * size) + 2 * grow;
        context.stroke();
        continue;
      }
    }
    context.fill();
    if (grow > 0) context.stroke();
  }
  context.restore();
}

/** `paintLine` for a line with pictures: all of its shadows, then all of its outlines, then the line. */
function paintPieces(context, pieces, x, y, style) {
  const { height, baseline } = metrics(context);
  const plain = { color: style.color, face: style.face, size: style.size, stands: style.stands };
  const passes = [
    style.shadow > 0 && visible(style.shadowColor) && { dx: style.shadow, words: { ...plain, color: style.shadowColor }, solid: style.shadowColor },
    style.outline > 0 && visible(style.outlineColor) && { dx: 0, words: { ...plain, outline: style.outline, outlineColor: style.outlineColor }, solid: style.outlineColor, grow: style.outline },
    { dx: 0, words: plain, solid: style.filled ? style.color : null },
  ];
  // A line that begins at the right has its first piece there.
  const standing = style.leftward ? [...pieces].reverse() : pieces;
  for (const pass of passes) {
    if (!pass) continue;
    let pen = x;
    for (const { words, picture } of standing) {
      if (!picture) {
        paintLine(context, words, pen + pass.dx, y + pass.dx, pass.words);
        pen += context.measureText(words).width;
        continue;
      }
      // On whole pixels, as natively, or its straight edges blur.
      const left = Math.round(pen + picture.margin * style.size);
      const top = Math.round(y - baseline + (height - picture.height * style.size) / 2);
      paintPicture(context, picture, left + pass.dx, top + pass.dx, style, pass);
      pen += advanceOf(context, picture, style.size);
    }
  }
}

/** hud_dvui's `paintLine`: the shadow, the outline stroked with round joins, then the text. */
function paintLine(context, text, x, y, style) {
  const pieces = piecesOf(text, style.pictures);
  if (pieces) {
    paintPieces(context, pieces, x, y, style);
    return;
  }
  if (style.stands) text = asItStands(text);
  if (style.shadow > 0 && visible(style.shadowColor)) {
    context.fillStyle = css(style.shadowColor);
    context.fillText(text, x + style.shadow, y + style.shadow);
  }
  if (style.outline > 0 && visible(style.outlineColor)) {
    // Saved, so the round join never reaches a box's square border.
    context.save();
    context.lineJoin = "round";
    context.lineWidth = 2 * style.outline;
    context.strokeStyle = css(style.outlineColor);
    context.strokeText(text, x, y);
    context.restore();
  }
  context.fillStyle = css(style.color);
  context.fillText(text, x, y);
}

/**
 * The top left corner of a HUD label whose words are `width` by `height`
 * (gpu/hud.zig `corner`): aligned on its point, and moved in by what the
 * picture would cut of it, outline and shadow counted, when it keeps itself
 * inside.
 */
export function labelCorner(label, width, height, picture) {
  const at = [label.x - label.align_x * width, label.y - label.align_y * height];
  if (!label.keep_inside) return at;
  const stroke = (label.outline > 0 ? Math.max(1, Math.round(label.outline)) + 2 : 0) + Math.ceil(Math.max(0, label.shadow));
  return at.map((edge, axis) => Math.max(stroke, Math.min(edge, [picture.width, picture.height][axis] - stroke - [width, height][axis])));
}

/**
 * hud_dvui's `drawGlow` (docs/UI.md -> "Styles and glow"): `paint()` draws the lit
 * shape in the glow's colour with the canvas's own blur under it, `glow_strength`
 * times over (the last at the fraction left), before the widget draws on top. The
 * page's blur is a Gaussian and the native one a halving chain; both spread about
 * `glow` pixels.
 */
function withGlow(context, widget, paint) {
  if (!(widget.glow > 0) || !(widget.glow_strength > 0) || !visible(widget.glow_color)) return;
  context.save();
  const seen = context.globalAlpha;
  context.shadowColor = css(widget.glow_color);
  // A canvas blurs by its own pixels, whatever is drawn bigger on it.
  context.shadowBlur = widget.glow * (widget.drawn ? widget.drawn[0] : 1);
  for (let left = Math.min(widget.glow_strength, 4); left > 0; left -= 1) {
    context.globalAlpha = seen * Math.min(1, left);
    paint();
  }
  context.restore();
}

/** A paragraph's words and the spaces between them; a picture is never broken, whatever is on it. */
const wordsOf = (paragraph) => (paragraph.includes("\uE0BF")
  ? paragraph.match(/(?:[\uE0A0-\uE0BE][^\uE0BF]*\uE0BF|\S)+|\s+/gu) ?? []
  : paragraph.split(/(\s+)/));

/** Greedy word wrap measured in the face (hud_dvui's `textLines`). */
function wrapLines(context, text, width, size, pictures) {
  const out = [];
  for (const paragraph of text.split("\n")) {
    if (!Number.isFinite(width)) {
      out.push(paragraph);
      continue;
    }
    let line = "";
    for (const word of wordsOf(paragraph)) {
      const candidate = line + word;
      if (line.trim() !== "" && measureLine(context, candidate, size, pictures) > width) {
        out.push(line.trimEnd());
        line = word.trimStart();
      } else {
        line = candidate;
      }
    }
    out.push(line.trimEnd());
  }
  return out;
}

/** Letters written from right to left, and the ones the engine drew in their joined form. */
const leftward = /[\u0590-\u08FF\u200F\uFB1D-\uFDFF\uFE70-\uFEFC]|[\u{10800}-\u{10FFF}\u{1E800}-\u{1EFFF}]/u;

/**
 * A line the engine has put in the order it stands (`ui/bidi.zig`): the canvas would turn its
 * right-to-left letters a second time, unless told that all of it goes to the right.
 */
const asItStands = (text) => (leftward.test(text) ? `\u202D${text}\u202C` : text);

/**
 * A widget's text in its box, clipped to it: the lines the engine's layout already put in their
 * places (`runs`), else wrapped here, centred vertically and aligned by `align_x`.
 */
function drawLabel(context, widget, alignX, pictures) {
  const [x, y, w, h] = widget.rect;
  if (!widget.text || w <= 0 || h <= 0) return;
  context.save();
  context.font = fontFor(widget.font, widget.text_size, widget.bold);
  context.textBaseline = "alphabetic";
  const size = Math.max(1, Math.round(widget.text_size));
  const { height, baseline } = metrics(context);
  if (widget.runs) context.direction = "ltr";
  const placed = widget.runs?.map((run) => [run.text, x + run.x, y + run.y]) ?? placeLines(context, widget, alignX, height, size, pictures);
  const asDrawn = { pictures, size, face: widget.font, stands: Boolean(widget.runs) };
  const paintLines = (style) => placed.forEach(([line, left, top]) => paintLine(context, line, left, top + baseline, { ...style, ...asDrawn }));
  // The glow first, outside the box's clip so it can spread past it.
  withGlow(context, widget, () => paintLines({ color: widget.glow_color, outline: widget.outline, outlineColor: widget.glow_color, filled: true }));
  context.beginPath();
  context.rect(x, y, w, h);
  context.clip();
  paintLines({ color: widget.text_color, outline: widget.outline, outlineColor: widget.outline_color, shadow: widget.shadow, shadowColor: widget.outline_color });
  context.restore();
}

/** The lines of `widget.text` that fit its box as `[line, left, top]` (hud_dvui's `placeLine`). */
function placeLines(context, widget, alignX, height, size, pictures) {
  const [x, y, w, h] = widget.rect;
  const lines = wrapLines(context, widget.text, widget.wrap ? w : Infinity, size, pictures);
  const top = y + Math.max(0, (h - height * lines.length) / 2);
  return lines.map((line, number) => [line, x + alignX * Math.max(0, w - measureLine(context, line, size, pictures)), top + number * height])
    .filter(([, , lineTop]) => lineTop < y + h);
}

/**
 * A round bar, or the filled part of one: what of its circle (a cooldown's shade: of its
 * box) lies between two turns from the top, as `ui/arc.zig` cuts it natively.
 */
function drawRound(context, widget) {
  if (!visible(widget.color)) return;
  const { shape, box, from, to, thickness, rounded } = widget.round;
  const [x, y, w, h] = box;
  if (!(w > 0) || !(h > 0) || !(to > from)) return;
  const begin = (from - 0.25) * 2 * Math.PI;
  const end = (Math.min(to, from + 1) - 0.25) * 2 * Math.PI;
  context.save();
  if (thickness > 0) {
    context.strokeStyle = css(widget.color);
    context.lineWidth = thickness;
    context.lineCap = rounded && to - from < 1 ? "round" : "butt";
    context.beginPath();
    context.arc(x + w / 2, y + h / 2, Math.max(w / 2 - thickness / 2, 0), begin, end);
    context.stroke();
  } else {
    if (shape === "sweep") {
      roundedRect(context, box, widget.radius);
      context.clip();
    }
    context.fillStyle = css(widget.color);
    context.beginPath();
    context.moveTo(x + w / 2, y + h / 2);
    context.arc(x + w / 2, y + h / 2, shape === "sweep" ? Math.hypot(w, h) : w / 2, begin, end);
    context.closePath();
    context.fill();
  }
  context.restore();
}

/** hud_dvui's `drawFrame`: a panel's, a list's or a row's glow, fill, picture and border. */
function drawFrame(context, widget, images) {
  if (widget.round) {
    drawRound(context, widget);
    return;
  }
  withGlow(context, widget, () => (widget.border > 0
    ? strokeBox(context, widget.rect, widget.glow_color, widget.border, widget.radius)
    : fillBox(context, widget.rect, widget.glow_color, widget.radius)));
  fillBox(context, widget.rect, widget.color, widget.radius);
  drawPanelImage(context, widget, images);
  if (widget.border > 0) strokeBox(context, widget.rect, widget.border_color, widget.border, widget.radius);
}

/** How thick a tick's line is, of its box's width (`gpu/paint.zig`'s `tick_thickness`). */
const tickThickness = 0.16;

const bow = [[0.27, 0.56], [0.27, 0.3], [0.34, 0.14], [0.5, 0.07], [0.66, 0.14]];
const lockBody = [0.5, [[0.12, 0.74], [0.88, 0.74]]];

/** A window's marks as lines in a box of 1 by 1, how thick each is first (`ui/marks.zig`). */
export const markLines = {
  cross: [[0.13, [[0.1, 0.1], [0.9, 0.9]]], [0.13, [[0.9, 0.1], [0.1, 0.9]]]],
  lock: [lockBody, [0.12, [...bow, [0.73, 0.3], [0.73, 0.56]]]],
  unlock: [lockBody, [0.12, [...bow, [0.73, 0.28]]]],
  grip: [[0.08, [[0.86, 0.2], [0.2, 0.86]]], [0.08, [[0.86, 0.5], [0.5, 0.86]]], [0.08, [[0.86, 0.78], [0.78, 0.86]]]],
};

/** hud_dvui's `drawMark`: a triangle in the words' colour, pointing `widget.mark`, a tick, or a window's. */
function drawMark(context, widget) {
  if (!widget.mark || !widget.mark_rect) return;
  const [x, y, w, h] = widget.mark_rect;
  if (widget.mark === "tick") {
    context.strokeStyle = css(widget.text_color);
    context.lineWidth = Math.max(w * tickThickness, 1.5);
    context.beginPath();
    context.moveTo(x + w * 0.08, y + h * 0.54);
    context.lineTo(x + w * 0.38, y + h * 0.84);
    context.lineTo(x + w * 0.92, y + h * 0.2);
    context.stroke();
    return;
  }
  for (const [thick, points] of markLines[widget.mark] ?? []) {
    context.strokeStyle = css(widget.text_color);
    context.lineWidth = Math.max(w * thick, 1);
    context.beginPath();
    points.forEach(([left, top], index) => (index === 0 ? context.moveTo(x + left * w, y + top * h) : context.lineTo(x + left * w, y + top * h)));
    context.stroke();
  }
  const corners = {
    up: [[x + w / 2, y], [x, y + h], [x + w, y + h]],
    down: [[x, y], [x + w / 2, y + h], [x + w, y]],
    left: [[x + w, y], [x, y + h / 2], [x + w, y + h]],
    right: [[x, y], [x, y + h], [x + w, y + h / 2]],
  }[widget.mark];
  if (!corners) return;
  context.fillStyle = css(widget.text_color);
  context.beginPath();
  corners.forEach(([left, top], index) => (index === 0 ? context.moveTo(left, top) : context.lineTo(left, top)));
  context.closePath();
  context.fill();
}

/**
 * An `Image`: the project file, fitted and cut at its round corners (but in a game made with
 * 1.0, `cut` false); its tint while it loads or when it is missing.
 */
function drawImage(context, widget, images) {
  const picture = widget.texture ? images.get(widget.texture) : null;
  if (!picture) {
    fillBox(context, widget.rect, widget.color, widget.radius);
    return;
  }
  const [x, y, w, h] = widget.rect;
  let drawW = w;
  let drawH = h;
  if (widget.fit === "contain" || widget.fit === "cover") {
    const scale = (widget.fit === "contain" ? Math.min : Math.max)(w / picture.width, h / picture.height);
    drawW = picture.width * scale;
    drawH = picture.height * scale;
  }
  const shown = [x + (w - drawW) / 2, y + (h - drawH) / 2, drawW, drawH];
  context.save();
  const isCut = widget.cut !== false;
  roundedRect(context, widget.fit === "contain" && isCut ? shown : widget.rect, isCut ? widget.radius : 0);
  context.clip();
  context.drawImage(picture, ...shown);
  context.restore();
}

/**
 * hud_dvui's `drawModel`: a 3D model's picture over its whole box (`modelPictures` in
 * `web/zigame.js` gave it to the widget; none while its model loads), and the ring of the focus.
 */
function drawModel(context, widget) {
  const [x, y, w, h] = widget.rect;
  if (widget.picture && w > 0 && h > 0) context.drawImage(widget.picture, x, y, w, h);
  if (widget.border > 0) strokeBox(context, widget.rect, widget.border_color, widget.border, widget.radius);
}

/**
 * hud_dvui's `drawPanelImage`: a `Panel`'s picture covering its box (cropped to
 * keep its shape, rounded by its corners), or with `image_slice` a nine-slice
 * frame whose border, `image_inset` wide here, is never stretched.
 */
function drawPanelImage(context, widget, images) {
  const picture = widget.texture ? images.get(widget.texture) : null;
  const [x, y, w, h] = widget.rect;
  if (!picture || picture.width < 1 || picture.height < 1 || w <= 0 || h <= 0) return;
  if (!(widget.image_slice > 0) || !(widget.image_inset > 0)) {
    const zoom = Math.max(w / picture.width, h / picture.height);
    const seenW = w / zoom;
    const seenH = h / zoom;
    context.save();
    roundedRect(context, widget.rect, widget.radius);
    context.clip();
    context.drawImage(picture, (picture.width - seenW) / 2, (picture.height - seenH) / 2, seenW, seenH, x, y, w, h);
    context.restore();
    return;
  }
  const slice = Math.min(widget.image_slice, picture.width / 2, picture.height / 2);
  const inset = Math.min(widget.image_inset, w / 2, h / 2);
  const xs = [x, x + inset, x + w - inset, x + w];
  const ys = [y, y + inset, y + h - inset, y + h];
  const us = [0, slice, picture.width - slice, picture.width];
  const vs = [0, slice, picture.height - slice, picture.height];
  for (let row = 0; row < 3; row += 1) {
    for (let column = 0; column < 3; column += 1) {
      const cellW = xs[column + 1] - xs[column];
      const cellH = ys[row + 1] - ys[row];
      const sourceW = us[column + 1] - us[column];
      const sourceH = vs[row + 1] - vs[row];
      if (cellW <= 0 || cellH <= 0 || sourceW <= 0 || sourceH <= 0) continue;
      context.drawImage(picture, us[column], vs[row], sourceW, sourceH, xs[column], ys[row], cellW, cellH);
    }
  }
}

/**
 * Paint one `zigame_web_ui()` document on `context` (its canvas the size of the
 * game's): the labels, then the widgets in layout order. `images` maps a
 * project-relative texture path to a loaded ImageBitmap (`imageLoader`); a check
 * may ask for the labels alone (`{ widgets: false }`) to compare them with a
 * native frame that has no screens up.
 */
export function paintUi(context, frame, images = new Map(), { labels = true, widgets = true } = {}) {
  context.clearRect(0, 0, context.canvas.width, context.canvas.height);
  context.textBaseline = "alphabetic";
  context.textAlign = "left";
  for (const label of labels ? frame.labels : []) {
    context.font = fontFor(label.font, label.size, label.bold);
    // Hebrew and Arabic: the canvas turns them, once it knows at which side the line begins.
    context.direction = label.leftward ? "rtl" : "ltr";
    const width = measureLine(context, label.text, label.size, frame.pictures);
    const { height, baseline } = metrics(context);
    const [x, y] = labelCorner(label, width, height, context.canvas);
    paintLine(context, label.text, x, y + baseline, {
      color: label.color, outline: label.outline, outlineColor: label.outline_color, shadow: label.shadow, shadowColor: label.shadow_color,
      pictures: frame.pictures, size: label.size, face: label.font, leftward: label.leftward,
    });
  }
  context.direction = "ltr";
  // What is in something that scrolls is cut off at its edges. Neighbours share the same edges,
  // so the clip is set once for a run of them.
  let clipped = "";
  for (const widget of widgets ? frame.widgets : []) {
    const wanted = widget.clip ? widget.clip.join() : "";
    if (wanted !== clipped) {
      if (clipped) context.restore();
      if (wanted) {
        context.save();
        context.beginPath();
        context.rect(...widget.clip);
        context.clip();
      }
      clipped = wanted;
    }
    if (widget.drawn) drawMoved(context, widget, images, frame.pictures);
    else drawWidget(context, widget, images, frame.pictures);
  }
  if (clipped) context.restore();
}

/** A widget on its way: painted as it stands at rest, bigger, somewhere else and fainter. */
function drawMoved(context, widget, images, pictures) {
  const [zoom, x, y, seen] = widget.drawn;
  context.save();
  context.transform(zoom, 0, 0, zoom, x, y);
  context.globalAlpha *= seen;
  drawWidget(context, widget, images, pictures);
  context.restore();
}

/** One widget, or one piece of a list (`part`), as hud_dvui's `drawNodes` draws it. */
function drawWidget(context, widget, images, pictures) {
  switch (widget.kind) {
    case "screen":
      if (widget.dim > 0) fillBox(context, widget.rect, widget.color, 0);
      break;
    case "panel":
    case "list":
    case "field":
    case "slider":
    case "tabs":
      drawFrame(context, widget, images);
      break;
    case "toggle":
    case "dropdown":
      drawFrame(context, widget, images);
      drawLabel(context, widget, widget.align_x, pictures);
      drawMark(context, widget);
      break;
    case "bar":
      drawFrame(context, widget, images);
      if (widget.fill_rect[2] > 0 && widget.fill_rect[3] > 0) fillBox(context, widget.fill_rect, widget.border_color, widget.radius);
      break;
    case "image":
      drawImage(context, widget, images);
      break;
    case "model":
      drawModel(context, widget);
      break;
    case "button":
      fillBox(context, widget.rect, widget.color, widget.radius);
      drawPanelImage(context, widget, images);
      if (widget.border > 0) strokeBox(context, widget.rect, widget.border_color, widget.border, widget.radius);
      drawLabel(context, widget, 0.5, pictures);
      break;
    case "text":
      drawLabel(context, widget, widget.align_x, pictures);
      break;
    case "save_slots":
      if (widget.border > 0) strokeBox(context, widget.rect, widget.border_color, widget.border, widget.radius);
      drawLabel(context, widget, widget.align_x, pictures);
      break;
    case "part":
      if (widget.part === "cell" || widget.part === "header_cell" || widget.part === "empty") {
        if (widget.border > 0) strokeBox(context, widget.rect, widget.border_color, widget.border, widget.radius);
        drawLabel(context, widget, widget.align_x, pictures);
        drawMark(context, widget);
      } else if (widget.part === "words" || widget.part === "link") {
        drawLabel(context, widget, widget.align_x, pictures);
      } else if (widget.part === "picture") {
        drawImage(context, widget, images);
      } else {
        drawFrame(context, widget, images);
        if (widget.part === "tab" || widget.part === "option" || widget.part === "title_bar") drawLabel(context, widget, widget.align_x, pictures);
        if (widget.mark) drawMark(context, widget);
      }
      break;
    default:
      break;
  }
}

/** Loads a texture path from the project's in-memory files once, into `images`. */
export function imageLoader(files, images = new Map()) {
  const requested = new Set();
  return (path) => {
    if (!path || requested.has(path)) return;
    requested.add(path);
    const bytes = files[`/game/${path}`];
    if (!bytes) return;
    createImageBitmap(new Blob([bytes])).then((bitmap) => images.set(path, bitmap)).catch(() => {});
  };
}
