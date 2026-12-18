// The screens and the HUD, painted by the page (docs/WEB.md -> "The screens
// and the HUD"). Natively dvui paints them over SDL (src/gpu/hud_dvui.zig); a
// browser has neither, so the page paints the SAME lists — `zigame_web_ui()`'s
// JSON: the HUD labels, then the screens' widgets from the engine's own layout
// pass — with a 2D context on a canvas layered over the WebGPU one. Every
// rectangle comes from the engine; this file only decides how a rectangle, a line
// of text and a picture look, and it follows hud_dvui.zig rule for rule (fill,
// focus ring, label centred in a button, outline stroked with round joins,
// shadow under it, greedy word wrap, a dimmer that covers what is under it, a
// glow under words or a panel, a panel's picture).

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

/** hud_dvui's `paintLine`: the shadow, the outline stroked with round joins, then the text. */
function paintLine(context, text, x, y, style) {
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
 * hud_dvui's `drawGlow` (docs/UI.md -> "Styles and glow"): `paint()` draws the lit
 * shape in the glow's colour with the canvas's own blur under it, `glow_strength`
 * times over (the last at the fraction left), before the widget draws on top. The
 * page's blur is a Gaussian and the native one a halving chain; both spread about
 * `glow` pixels.
 */
function withGlow(context, widget, paint) {
  if (!(widget.glow > 0) || !(widget.glow_strength > 0) || !visible(widget.glow_color)) return;
  context.save();
  context.shadowColor = css(widget.glow_color);
  context.shadowBlur = widget.glow;
  for (let left = Math.min(widget.glow_strength, 4); left > 0; left -= 1) {
    context.globalAlpha = Math.min(1, left);
    paint();
  }
  context.restore();
}

/** Greedy word wrap measured in the face (hud_dvui's `textLines`). */
function wrapLines(context, text, width) {
  const out = [];
  for (const paragraph of text.split("\n")) {
    if (!Number.isFinite(width)) {
      out.push(paragraph);
      continue;
    }
    let line = "";
    for (const word of paragraph.split(/(\s+)/)) {
      const candidate = line + word;
      if (line.trim() !== "" && context.measureText(candidate).width > width) {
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

/** A widget's text in its box: wrapped, centred vertically, aligned by `align_x`, clipped. */
function drawLabel(context, widget, alignX) {
  const [x, y, w, h] = widget.rect;
  if (!widget.text || w <= 0 || h <= 0) return;
  context.save();
  context.font = fontFor(widget.font, widget.text_size, widget.bold);
  context.textBaseline = "alphabetic";
  const lines = wrapLines(context, widget.text, widget.wrap ? w : Infinity);
  const { height, baseline } = metrics(context);
  const top = y + Math.max(0, (h - height * lines.length) / 2);
  const paintLines = (style) => lines.forEach((line, number) => {
    const measured = context.measureText(line).width;
    const lineTop = top + number * height;
    if (lineTop >= y + h) return;
    paintLine(context, line, x + alignX * Math.max(0, w - measured), lineTop + baseline, style);
  });
  // The glow first, outside the box's clip so it can spread past it.
  withGlow(context, widget, () => paintLines({ color: widget.glow_color, outline: widget.outline, outlineColor: widget.glow_color }));
  context.beginPath();
  context.rect(x, y, w, h);
  context.clip();
  paintLines({ color: widget.text_color, outline: widget.outline, outlineColor: widget.outline_color, shadow: widget.shadow, shadowColor: widget.outline_color });
  context.restore();
}

/** An `Image`: the project file, fitted; its tint while it loads or when it is missing. */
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
  context.save();
  context.beginPath();
  context.rect(x, y, w, h);
  context.clip();
  context.drawImage(picture, x + (w - drawW) / 2, y + (h - drawH) / 2, drawW, drawH);
  context.restore();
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
  for (const label of labels ? frame.labels : []) {
    context.font = fontFor(label.font, label.size, label.bold);
    const width = context.measureText(label.text).width;
    const { height, baseline } = metrics(context);
    const x = label.x - label.align_x * width;
    const y = label.y - label.align_y * height;
    paintLine(context, label.text, x, y + baseline, {
      color: label.color, outline: label.outline, outlineColor: label.outline_color, shadow: label.shadow, shadowColor: label.shadow_color,
    });
  }
  for (const widget of widgets ? frame.widgets : []) {
    switch (widget.kind) {
      case "screen":
        if (widget.dim > 0) fillBox(context, widget.rect, widget.color, 0);
        break;
      case "panel":
        withGlow(context, widget, () => (widget.border > 0
          ? strokeBox(context, widget.rect, widget.glow_color, widget.border, widget.radius)
          : fillBox(context, widget.rect, widget.glow_color, widget.radius)));
        fillBox(context, widget.rect, widget.color, widget.radius);
        drawPanelImage(context, widget, images);
        if (widget.border > 0) strokeBox(context, widget.rect, widget.border_color, widget.border, widget.radius);
        break;
      case "bar":
        fillBox(context, widget.rect, widget.color, widget.radius);
        if (widget.fill_rect[2] > 0 && widget.fill_rect[3] > 0) fillBox(context, widget.fill_rect, widget.border_color, widget.radius);
        break;
      case "image":
        drawImage(context, widget, images);
        break;
      case "button":
        fillBox(context, widget.rect, widget.color, widget.radius);
        if (widget.focused && widget.border > 0) strokeBox(context, widget.rect, widget.border_color, widget.border, widget.radius);
        drawLabel(context, widget, 0.5);
        break;
      case "text":
        drawLabel(context, widget, widget.align_x);
        break;
      case "save_slots":
        if (widget.border > 0) strokeBox(context, widget.rect, widget.border_color, widget.border, widget.radius);
        drawLabel(context, widget, widget.align_x);
        break;
      default:
        break;
    }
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
