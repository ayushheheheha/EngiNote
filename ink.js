// ink.js — freehand annotation layer for EngiNote. Plain ES module.
// The flow pen's shape comes from perfect-freehand, kept beside this file.
import { getStroke } from './perfect-freehand.js';
import { recognise, aim } from './shapes.js';

const NS = 'http://www.w3.org/2000/svg';
const HIGHLIGHTER_SCALE = 5;      // highlighter width = size * this
const HIGHLIGHTER_OPACITY = 0.35;
const ERASER_RADIUS = 8;          // page px, on top of half the stroke's width; the default, see setEraserSize()
// A pointer's positions are never a clean line: the hand shakes, and a device may report whole
// pixels only, which turns a slow diagonal into stairs. Zoomed in, a line drawn straight through
// them looks lumpy. So the ink follows a point that trails the tip, pulled along behind it:
const SMOOTH = 3;                 // screen px the ink trails the tip by, about; bumps shorter than a few times this are ironed out
const LEAD_MAX = 30;               // screen px: the furthest the ink is drawn ahead of the tip, by the browser's prediction (toGuess)
const MIN_STEP = 2;               // screen px between the points that are kept
const MAX_HISTORY = 100;
// A glow stroke is its line drawn several times over: wide and faint underneath, then narrower and
// stronger, then the line itself with a pale core. [width factor, opacity] per halo layer, widest first.
// (A blur filter would look softer, but one per stroke is what makes a full page slow to repaint.)
const GLOW_HALO = [[5, 0.1], [3.2, 0.16], [2, 0.26]];
const GLOW_CORE = [0.35, 0.6];    // the pale line down the middle: width factor, opacity
// The tools, each with its cursor. 'pen' draws an even line; 'flow' is the pen whose line swells and
// thins as it is drawn; 'glow' is an even line with a halo.
const CURSORS = { pen: 'crosshair', flow: 'crosshair', glow: 'crosshair', highlighter: 'crosshair', eraser: 'cell', hand: 'grab', lasso: 'crosshair', text: 'text' };
// How perfect-freehand shapes a flow stroke. thinning: how much pressure changes the width (at
// pressure 0.5 the line is exactly `size` wide). streamline: how far the line lags the hand to
// take the shake out. Chosen by eye in a browser: tune on the real device.
const FLOW = { thinning: 0.6, smoothing: 0.6, streamline: 0.6 };
// The laser pointer: a tool that draws a glowing line to point with. The line fades once the tip
// lifts and is never one of the strokes.
CURSORS.laser = 'crosshair';
const LASER_FADE = 1500;          // ms the line takes to go
// Hold the tip still at the end of a stroke and the stroke becomes the shape it was meant to be
// (shapes.js decides which, if any). Chosen without the hardware to hand: calibrate on the real device.
const HOLD_MS = 500;              // how long the tip must rest
const HOLD_SLOP = 4;              // screen px it may stray while it rests
const MIN_SHAPE = 24;             // screen px: no line shorter than this is straightened (a closed shape must be half as big again)

// Stylus and palm tuning. Chosen without the hardware to hand: calibrate on the real device.
const PRESSURE_SMOOTH = 0.6;      // weight of the previous sample when smoothing raw pressure
const PALM_AFTER_PEN = 300;       // ms after the stylus leaves the page: a touch landing this soon is taken for the palm
const PALM_SIZE = 90;             // CSS px: a touch whose contact is wider and taller than this is a palm, whatever else is going on
const PAN_SLOP = 8;               // screen px a finger must travel before it starts to scroll or zoom
const TAP_MS = 250;               // longest a finger may stay down and still count as a tap
const LONG_PRESS_MS = 550;        // how long one finger must stay put to be a long press
const DOUBLE_TAP_MS = 400;        // longest gap between the two taps of a double tap
const DOUBLE_TAP_DIST = 40;       // screen px the two taps may be apart

const round2 = n => Math.round(n * 100) / 100;

// ---------- pure geometry (no DOM) ----------

/** Rendered width of a stroke in page pixels (for a flow stroke: its width at pressure 0.5). */
export function strokeWidth(stroke) {
  return stroke.tool === 'highlighter' ? stroke.size * HIGHLIGHTER_SCALE : stroke.size;
}

// A flow stroke is drawn as one filled outline, not a stroked line. Besides 'flow' strokes these
// are the strokes of the earlier "crayon": saved as 'pen', with a pressure on every point.
const isFlow = stroke => stroke.tool === 'flow' || stroke.points[0].length > 2;

/** How see-through a stroke is drawn, 0..1. The highlighter's default is for strokes saved before pens had their own. */
export const opacityOf = stroke => stroke.opacity ?? (stroke.tool === 'highlighter' ? HIGHLIGHTER_OPACITY : 1);

// ---------- smoothing a stroke's points ----------
// A hand is never steady, and the points it leaves are not a clean curve: they shake by a pixel or two, and a pointer
// that reports whole pixels leaves steps. Drawn as they are, that is a wobbly, "grainy" line, most plainly zoomed in.
// So a stroke is drawn through a smoothed copy of its points: each point is pulled towards its neighbours a few times
// over (a binomial blur, which unlike a spline never overshoots), except at the sharp corners of the writing, which
// stay sharp. The stroke as saved is never changed: it is the points that were drawn, and this only draws them.
const SMOOTH_PASSES = 4;     // each pass spreads a point's noise over its neighbours; more is smoother and rounds curves a little more
const CORNER_TURN = 1.15;    // radians (about 66 degrees): a turn this sharp, seen over three points either side, is a corner
const CORNER_LOOK = 3;       // points either side of a candidate corner
const CORNER_MIN = 1.2;      // page px: the arms of a corner must be longer than this, or it is only tremor at rest
let smoothing = true;
/** Turn the smoothing off (a test hook: compare the line as drawn with the smoothed one). */
export const setSmoothing = on => { smoothing = !!on; };

/** `a` blurred `passes` times with its two ends fixed; [from, to] is the stretch worked on, ends included. */
function blur(a, from, to, passes) {
  for (let t = 0; t < passes; t++) {
    let before = a[from];
    for (let i = from + 1; i < to; i++) {
      const here = a[i];
      a[i] = (before + 2 * here + a[i + 1]) / 4;
      before = here;
    }
  }
}

const smoothed = new WeakMap(); // a finished stroke's points -> their smoothed copy: a stroke is never changed once committed
function smoothFresh(points) {
  const n = points.length;
  const x = points.map(p => p[0]), y = points.map(p => p[1]);
  // Corners: where the line turns sharply, and no sharper turn lies within a few points of it.
  const turn = new Array(n).fill(0);
  for (let i = CORNER_LOOK; i < n - CORNER_LOOK; i++) {
    const ax = x[i] - x[i - CORNER_LOOK], ay = y[i] - y[i - CORNER_LOOK], bx = x[i + CORNER_LOOK] - x[i], by = y[i + CORNER_LOOK] - y[i];
    const la = Math.hypot(ax, ay), lb = Math.hypot(bx, by);
    if (la > CORNER_MIN && lb > CORNER_MIN) turn[i] = Math.acos(Math.max(-1, Math.min(1, (ax * bx + ay * by) / (la * lb))));
  }
  const stops = [0];
  for (let i = CORNER_LOOK; i < n - CORNER_LOOK; i++) {
    if (turn[i] < CORNER_TURN) continue;
    let best = true;
    for (let k = Math.max(0, i - CORNER_LOOK); k <= Math.min(n - 1, i + CORNER_LOOK); k++) if (turn[k] > turn[i] || (turn[k] === turn[i] && k < i)) best = false;
    if (best) stops.push(i);
  }
  stops.push(n - 1);
  for (let k = 0; k + 1 < stops.length; k++) { // each stretch between corners is smoothed on its own
    blur(x, stops[k], stops[k + 1], SMOOTH_PASSES);
    blur(y, stops[k], stops[k + 1], SMOOTH_PASSES);
  }
  const out = points.map((p, i) => [round2(x[i]), round2(y[i])]);
  if (points[0].length > 2) { // pressure is smoothed over the whole stroke, corners included, and more: width must change gently
    const pr = points.map(p => p[2]);
    blur(pr, 0, n - 1, SMOOTH_PASSES * 2);
    out.forEach((q, i) => q.push(round2(pr[i])));
  }
  return out;
}

/** `points` as they are drawn: smoothed. `done`: a finished stroke, whose result is kept. */
function drawn(points, done) {
  if (!smoothing || points.length < 7) return points;
  if (!done) return smoothFresh(points);
  let result = smoothed.get(points);
  if (!result) smoothed.set(points, result = smoothFresh(points));
  return result;
}

// Path data for the outline of a flow stroke. Its points are [x, y] or, from a stylus that reports
// it, [x, y, pressure]; without pressure the width follows the speed of the hand instead.
// `done` is false while the stroke is still being drawn (its end then trails the pointer a little).
function flowData(stroke, done) {
  const points = drawn(stroke.points, done);
  const edge = getStroke(points, { ...FLOW, size: stroke.size, simulatePressure: points[0].length < 3, last: done });
  const n = edge.length;
  if (n < 4) return '';
  // Curves through the midpoints of the outline's points, as the library's notes suggest.
  const half = (a, b) => `${round2((a[0] + b[0]) / 2)} ${round2((a[1] + b[1]) / 2)}`;
  let d = `M${round2(edge[0][0])} ${round2(edge[0][1])}Q${round2(edge[1][0])} ${round2(edge[1][1])} ${half(edge[1], edge[2])}T`;
  for (let i = 2; i < n - 1; i++) d += half(edge[i], edge[i + 1]) + ' ';
  return d + 'Z';
}

/** Path data for any stroke: an outline to fill for a flow stroke, a line to stroke otherwise. */
export function strokeData(stroke, done = true) {
  return isFlow(stroke) ? flowData(stroke, done) : pathData(drawn(stroke.points, done));
}

const boxes = new WeakMap();
/** [minX, minY, maxX, maxY] of a stroke's ink. Cached: a stroke is never changed once it is committed. */
export function boxOf(stroke) {
  let box = boxes.get(stroke);
  if (!box) {
    // A flow stroke at full pressure is 1 + thinning times its size across: allow the whole size either side.
    const half = isFlow(stroke) ? stroke.size : strokeWidth(stroke) / 2;
    box = [Infinity, Infinity, -Infinity, -Infinity];
    for (const [x, y] of stroke.points) {
      if (x < box[0]) box[0] = x;
      if (y < box[1]) box[1] = y;
      if (x > box[2]) box[2] = x;
      if (y > box[3]) box[3] = y;
    }
    box[0] -= half; box[1] -= half; box[2] += half; box[3] += half;
    boxes.set(stroke, box);
  }
  return box;
}

/** SVG path data for [[x, y], ...]: quadratic curves through the midpoints of successive points. */
export function pathData(points) {
  const n = points ? points.length : 0;
  if (!n) return '';
  const [x0, y0] = points[0];
  // A near-zero-length segment plus round caps renders as a dot in every browser.
  if (n === 1) return `M${x0} ${y0}l0.01 0`;
  let d = `M${x0} ${y0}`;
  for (let i = 1; i < n - 1; i++) {
    const [x, y] = points[i];
    const [nx, ny] = points[i + 1];
    d += `Q${x} ${y} ${round2((x + nx) / 2)} ${round2((y + ny) / 2)}`;
  }
  const [xe, ye] = points[n - 1];
  return `${d}L${xe} ${ye}`;
}

/** Distance from point p to the segment a-b. */
export function distToSegment(px, py, ax, ay, bx, by) {
  const dx = bx - ax, dy = by - ay;
  const len2 = dx * dx + dy * dy;
  const t = len2 ? Math.max(0, Math.min(1, ((px - ax) * dx + (py - ay) * dy) / len2)) : 0;
  const ex = px - (ax + t * dx), ey = py - (ay + t * dy);
  return Math.sqrt(ex * ex + ey * ey); // not Math.hypot: that is many times slower in Safari, and this runs for every segment near the eraser
}

/** True if (x, y) is within `radius` of the stroke's inked area. */
export function hitStroke(stroke, x, y, radius = ERASER_RADIUS) {
  const pts = stroke.points;
  if (!pts.length) return false;
  const reach = radius + strokeWidth(stroke) / 2;
  for (let i = 0; i < Math.max(1, pts.length - 1); i++) {
    const a = pts[i], b = pts[i + 1] || a;
    if (distToSegment(x, y, a[0], a[1], b[0], b[1]) <= reach) return true;
  }
  return false;
}

/** True if any of the `steps` points along the sweep (x0, y0) to (x1, y1) is within `radius` of the stroke's
    inked area: hitStroke for each of them at once. A segment too far from the whole sweep to be reached is
    passed over with a few comparisons, which matters for a long stroke the eraser is only beside. */
function hitSweep(stroke, x0, y0, x1, y1, steps, radius) {
  const pts = stroke.points;
  if (!pts.length) return false;
  const reach = radius + strokeWidth(stroke) / 2;
  const left = Math.min(x0, x1) - reach, right = Math.max(x0, x1) + reach;
  const top = Math.min(y0, y1) - reach, bottom = Math.max(y0, y1) + reach;
  for (let i = 0; i < Math.max(1, pts.length - 1); i++) {
    const a = pts[i], b = pts[i + 1] || a;
    if (a[0] < left && b[0] < left || a[0] > right && b[0] > right || a[1] < top && b[1] < top || a[1] > bottom && b[1] > bottom) continue;
    for (let k = 1; k <= steps; k++) {
      if (distToSegment(x0 + (x1 - x0) * k / steps, y0 + (y1 - y0) * k / steps, a[0], a[1], b[0], b[1]) <= reach) return true;
    }
  }
  return false;
}

// Saved data comes from outside: keep only strokes that can be drawn, in canonical shape.
function normalise(list) {
  return (Array.isArray(list) ? list : [])
    .filter(s => s && Array.isArray(s.points) && s.points.length)
    .map(s => ({
      tool: s.tool === 'highlighter' || s.tool === 'glow' || s.tool === 'flow' ? s.tool : 'pen',
      color: String(s.color || '#000'),
      size: +s.size > 0 ? +s.size : 3,
      ...(s.opacity > 0 && s.opacity <= 1 ? { opacity: +s.opacity } : {}),
      points: s.points,
    }));
}

// ---------- drawing a stroke ----------

// A round-ended line along path data `d`.
function line(d, colour, width, opacity = 1) {
  const p = document.createElementNS(NS, 'path');
  p.setAttribute('d', d);
  p.setAttribute('fill', 'none');
  p.setAttribute('stroke', colour);
  p.setAttribute('stroke-width', width);
  p.setAttribute('stroke-linecap', 'round');
  p.setAttribute('stroke-linejoin', 'round');
  if (opacity < 1) p.setAttribute('stroke-opacity', opacity);
  return p;
}

/** The element that draws a stroke: a <path>, or for a glow stroke a <g> of them sharing one path data.
    `done`: the stroke is complete (false for the one being drawn). Out here, and not in the engine,
    so that anything else that shows ink as the editor does (an export) draws it with the same code. */
export function makeEl(s, done = true) {
  const d = strokeData(s, done);
  let el;
  if (isFlow(s)) {
    el = document.createElementNS(NS, 'path');
    el.setAttribute('d', d);
    el.setAttribute('fill', s.color);
  } else if (s.tool === 'glow') {
    el = document.createElementNS(NS, 'g');
    for (const [factor, faint] of GLOW_HALO) el.appendChild(line(d, s.color, s.size * factor, faint));
    el.appendChild(line(d, s.color, s.size));
    el.appendChild(line(d, '#fff', s.size * GLOW_CORE[0], GLOW_CORE[1]));
  } else {
    el = line(d, s.color, strokeWidth(s));
    if (s.tool === 'highlighter') el.style.mixBlendMode = 'multiply';
  }
  // On the whole element, so a stroke does not darken where it crosses itself.
  if (opacityOf(s) < 1) el.setAttribute('opacity', opacityOf(s));
  return el;
}

// ---------- engine ----------

// onZoom(factor, x, y, hold) is called as two fingers move: zoom by `factor` and keep page point
// `hold` (viewBox units) at screen position (x, y). onZoomEnd() follows once, when that gesture is over.
// onErase() is called after an erasing gesture that removed at least one stroke.
// onLongPress(point, x, y) is called when one finger is held still on the page for a moment: the page point, and the screen position.
// onTap(point) is called when a finger taps the page (a short, still touch; page units), for a tool used by tapping (text).
// The note's items (text boxes and pictures: items.js) are kept here with the strokes, so that undo and redo
// take both back together; this file does not draw them or look inside them beyond where they are:
// each has x, y (top left), w and h in page px, and is never changed once made.
// `surface` is the element whose pointer events are handled: the svg itself, or something around
// it (the app passes the whole note window, so fingers can pan and pinch on the margin too).
// Strokes and erasing still only start on the svg.
export function createInk(svg, { scroller, surface = svg, onChange, onZoom, onZoomEnd, onDoubleTap, onErase, onTap, onLongPress } = {}) {
  let tool = 'pen', color = '#000', size = 3, opacity = 1;
  // Committed strokes; the array is replaced, never mutated. A stroke's `tool` is how it is drawn:
  // 'pen', 'flow', 'highlighter' or 'glow'.
  let strokes = [];
  let items = [];   // the note's text boxes and pictures: replaced, never mutated, like `strokes`
  const undoStack = [], redoStack = [];   // snapshots, { strokes, items }
  // Gesture in progress: draw {id, touch, at, stroke, path, tip, soft, kept} or erase {id, touch, at, before, last}.
  // `at` is the pointer's last screen position; `touch` marks a finger (it may turn out to be a pinch or a palm).
  // While drawing, in screen px: `tip` is the last position reported, `soft` the smoothed point trailing
  // it (see SMOOTH), `kept` the last one that became a point of the stroke.
  let act = null;
  // The lasso (and the text tool) is a tool the engine only carries the pointer for. Which pointer may
  // use it is decided here exactly as for a pen (so a palm can no more move ink than leave a mark); what
  // its gesture does is the handler's business (see setHandler). A gesture is {id, touch, at, own}, `own` its handler.
  const handlers = {};
  // Pointers that pan: id -> {x, y, ox, oy, touch, live, spent}, in the order they landed. The last two also pinch-zoom:
  // a thumb resting on the glass from before, or a finger whose lift was never reported, is no part of a pinch.
  // `spent`: a pinch ended while this finger was still down, so alone it no longer scrolls (it may join a new pinch).
  const pans = new Map();
  let team = [];            // ids of the two fingers of the gesture in progress; a third touch landing later does not change it
  let grab = null;          // the page point a two-finger gesture took hold of; it stays under the fingers' centre
  let zooming = false;      // onZoom has been called in the current two-finger gesture, so onZoomEnd is owed
  // Fingers scroll and zoom; only a stylus or mouse draws. That is the palm rejection that matters:
  // a hand on the screen can never leave a mark. setFingerDraw(true) lets one finger draw instead
  // (two still pan and zoom), for people without a stylus.
  let fingerDraw = false;
  // Whether the stylus is touching the page, from our own down/up bookkeeping: `buttons` and
  // `pressure` on its move events are not dependable across browsers.
  let penDown = false;
  let vel = null;     // scroll velocity of a one-pointer pan in px/ms: {x, y, t}
  let glide = 0;      // rAF handle of the inertia scroll after a flick
  let lastContact = -Infinity;   // event time of the stylus last touching the page
  const fingers = new Map();   // every finger on the page, palm or not: id -> {x, y, t, solo}, to spot taps
  let lastTap = null;          // {x, y, t} of a finger tap that may become a double tap
  let press = 0;               // the timer of a finger that may turn out to be a long press
  const noPress = () => { clearTimeout(press); press = 0; };
  let smooth = SMOOTH;         // screen px the ink trails the tip by: the pen's "stability", see setStability()
  let hold = HOLD_MS;          // see setHold()

  surface.style.touchAction = svg.style.touchAction = 'none';
  svg.style.cursor = CURSORS[tool];
  // Safari on iPad: with Scribble switched on, the system swallows Apple Pencil pointer events on a
  // page unless the matching touch events are cancelled. This also stops its double-tap zoom.
  for (const type of ['touchstart', 'touchmove', 'touchend']) {
    surface.addEventListener(type, e => { if (e.cancelable) e.preventDefault(); }, { passive: false });
  }

  // The strokes live in their own group, in order; the tip preview sits after it, so above them all.
  const layer = document.createElementNS(NS, 'g');
  layer.style.pointerEvents = 'none';   // a stroke is never what a pointer lands on: the browser need not test its shape on every move near it
  svg.appendChild(layer);
  // The stroke being drawn goes on an svg of its own over the page, which the browser keeps as a layer
  // of its own: each step of the stroke then redraws that one stroke, not all the ink under it (which
  // grows with the note, and is what made writing lag deep into one). The highlighter stays among the
  // strokes: it multiplies with what is under it, and alone on a layer there would be nothing to show.
  const live = document.createElementNS(NS, 'svg');
  live.style.cssText = 'position:absolute;inset:0;width:100%;height:100%;pointer-events:none;will-change:transform';
  if (svg.parentNode) {
    svg.after(live);
    const mirror = () => { const box = svg.getAttribute('viewBox'); if (box) live.setAttribute('viewBox', box); };
    mirror();
    new MutationObserver(mirror).observe(svg, { attributes: true, attributeFilter: ['viewBox'] });
  }
  const drawnOn = name => (live.isConnected && name !== 'highlighter' ? live : layer);
  // Laser lines, drawn and fading, have a group of their own above the strokes: they are not strokes.
  const beams = document.createElementNS(NS, 'g');
  svg.appendChild(beams);

  // The tip's circle. For a drawing tool it is a preview under a hovering stylus (Apple Pencil hover,
  // S Pen, Surface Pen): the size and colour the line will have. For the eraser it is the area that
  // erases: shown under a hovering stylus or mouse, and for as long as the eraser is being dragged.
  const nib = document.createElementNS(NS, 'circle');
  nib.setAttribute('stroke-width', 1.5);
  nib.setAttribute('vector-effect', 'non-scaling-stroke');   // the ring stays 1.5px on screen at any zoom
  nib.style.pointerEvents = 'none';
  nib.style.display = 'none';
  (live.isConnected ? live : svg).appendChild(nib); // on the live layer too: moving the ring must not redraw the ink
  let eraserRadius = ERASER_RADIUS;

  function showNib(e) {
    // The lasso and the text tool have no tip to preview. (The eraser end of a stylus still erases with it, and shows its ring.)
    if (handlers[tool] && !(act && act.before)) { nib.style.display = 'none'; return; }
    const erasing = act && !act.path;
    if (erasing && act.id !== e.pointerId) return;   // while erasing, only the eraser's own pointer moves the ring
    const hovering = !erasing && tool !== 'hand' && svg.contains(e.target) &&
      (e.pointerType === 'pen' ? !penDown : e.pointerType === 'mouse' && tool === 'eraser' && e.buttons === 0);
    if (!erasing && !hovering && e.pointerType === 'touch') return;   // a finger elsewhere leaves a stylus's preview alone
    const pt = (erasing || hovering) && toPoint(e, erasing ? act.box : undefined);
    nib.style.display = pt ? '' : 'none';
    if (!pt) return;
    const rubber = erasing || tool === 'eraser';
    nib.setAttribute('cx', pt[0]);
    nib.setAttribute('cy', pt[1]);
    nib.setAttribute('r', rubber ? eraserRadius : Math.max(1.5, strokeWidth({ tool, size }) / 2));
    nib.setAttribute('fill', rubber ? '#888' : color);
    nib.setAttribute('fill-opacity', rubber ? 0.15 : 0.5 * opacity);
    nib.setAttribute('stroke', rubber ? '#888' : 'none');
  }

  const getStrokes = () => strokes.slice();
  const changed = () => { if (onChange) onChange(getStrokes(), items.slice()); };

  // New path data for a stroke's element, while the stroke is being drawn.
  function setData(el, d) {
    for (const p of el.tagName === 'g' ? el.children : [el]) p.setAttribute('d', d);
  }

  // stroke -> its element. Building and painting one is the costly part, so each stroke gets one
  // for life, and it is re-attached, not rebuilt, when the stroke comes back (undo, redo).
  const elOf = new WeakMap();
  function pathOf(s) {
    let p = elOf.get(s);
    if (!p) elOf.set(s, p = makeEl(s));
    return p;
  }

  // Make the page show exactly the current strokes, in order, touching only the elements that differ.
  function render() {
    const wanted = strokes.map(pathOf);
    const keep = new Set(wanted);
    for (const el of [...layer.children]) if (!keep.has(el)) el.remove();
    // What is left is in the right relative order (strokes never reorder), so only the gaps need filling.
    wanted.forEach((el, i) => { if (layer.children[i] !== el) layer.insertBefore(el, layer.children[i] || null); });
  }

  function commit(next, prev = strokes, prevItems = items) {
    undoStack.push({ strokes: prev, items: prevItems });
    if (undoStack.length > MAX_HISTORY) undoStack.shift();
    redoStack.length = 0;
    strokes = next;
    changed();
  }

  // Add the tip's own position to the stroke being drawn, as its last point, unless it is there already.
  function toTip(a, box) {
    const pts = a.stroke.points, last = pts[pts.length - 1];
    const pt = toPoint({ clientX: a.tip[0], clientY: a.tip[1] }, box);
    if (!pt || (pt[0] === last[0] && pt[1] === last[1])) return false;
    if (last.length > 2) pt.push(last[2]);
    pts.push(pt);
    return true;
  }

  // Where the pen is about to be, for show: the last point the browser predicts (a frame or two ahead; Safari has
  // it on recent iPadOS, elsewhere there is none and nothing changes). Added to the stroke being drawn as one more
  // point, and taken off again by the caller once drawn, so a stroke never keeps a guess. Not further than
  // LEAD_MAX screen px from the tip: a wild guess is worse than none.
  function toGuess(e, a, box) {
    const guess = e.getPredictedEvents?.().at(-1);
    if (!guess || Math.hypot(guess.clientX - a.tip[0], guess.clientY - a.tip[1]) > LEAD_MAX) return false;
    const pt = toPoint(guess, box), pts = a.stroke.points, last = pts[pts.length - 1];
    if (!pt || (pt[0] === last[0] && pt[1] === last[1])) return false;
    if (last.length > 2) pt.push(last[2]);
    pts.push(pt);
    return true;
  }

  // Start waiting for the tip to be held still: when it lands, and again each time it leaves the
  // spot it was resting on. (A wait left over from a stroke that has ended does nothing: see snap.)
  function rest(a) {
    clearTimeout(a.timer);
    a.rested = a.tip;
    a.timer = setTimeout(snap, hold, a);
  }

  // Make `points` the stroke being drawn. A flow stroke gets the same pressure all along, so that a shape is evenly wide.
  function shapeTo(a, points) {
    a.stroke.points = a.stroke.tool === 'flow' ? points.map(([x, y]) => [x, y, 0.5]) : points;
    setData(a.path, strokeData(a.stroke));
  }

  // The tip has rested at the end of stroke `a`: if what it drew is a shape, the stroke becomes that shape.
  function snap(a) {
    if (act !== a) return;   // that stroke is over
    const end = toPoint({ clientX: a.tip[0], clientY: a.tip[1] });
    if (!end) return;
    const perPx = svg.viewBox.baseVal.width / svg.getBoundingClientRect().width;   // page units to a screen px
    const shape = recognise([...a.stroke.points, end], MIN_SHAPE * perPx);
    if (!shape) return;      // not a shape: it stays as drawn, and may be held again further on
    a.shape = shape;
    a.rested = null;         // nothing more to wait for
    shapeTo(a, shape.points);
  }

  // Commit whatever pen/mouse gesture is in progress. Safe to call any time.
  function finish() {
    const a = act;
    if (!a) return;
    act = null;
    if (a.own) return a.own.up();
    if (a.pending) flushErased(a);
    if (a.laser) {
      a.path.animate({ opacity: 0 }, { duration: LASER_FADE, easing: 'ease-in', fill: 'forwards' }).onfinish = () => a.path.remove();
    } else if (a.path) {
      if (!a.shape) toTip(a);   // the line ends where the tip left the page, not where the trailing point had got to
      setData(a.path, strokeData(a.stroke));   // its finished shape
      if (a.path.parentNode !== layer) layer.appendChild(a.path);   // off its own layer, in among the strokes
      elOf.set(a.stroke, a.path);
      commit([...strokes, a.stroke]);
    } else if (strokes !== a.before) {
      commit(strokes, a.before);   // everything erased in this drag = one undo step
      if (onErase) onErase();
    }
  }

  // Pointer position in viewBox units, from where the svg really is on screen (read fresh every
  // time: zoom, scroll and viewBox change). Not getScreenCTM(): Safari's ignores a CSS transform on
  // an ancestor (WebKit bug 209220), and the app zooms the page with one, so ink landed off the tip.
  // `box`: where the svg is, when the caller has just asked: each ask makes the browser lay the page
  // out again, and a move event may carry a handful of positions.
  function toPoint(e, box = svg.getBoundingClientRect()) {
    const view = svg.viewBox.baseVal;
    if (!box.width || !box.height || !view.width) return null;
    return [
      round2(view.x + (e.clientX - box.left) / box.width * view.width),
      round2(view.y + (e.clientY - box.top) / box.height * view.height),
    ];
  }

  // Erase along the eraser's path from a.last to `to`. It has to stay cheap on a full page, since it
  // runs on every pointer move: only strokes whose bounding box the sweep reaches are examined, and
  // only the elements of the strokes that go are touched.
  function eraseAlong(a, to) {
    const [x0, y0] = a.last, [x1, y1] = to;
    a.last = to;
    const left = Math.min(x0, x1) - eraserRadius, right = Math.max(x0, x1) + eraserRadius;
    const top = Math.min(y0, y1) - eraserRadius, bottom = Math.max(y0, y1) + eraserRadius;
    // Sampled along the sweep, a radius apart, so a fast swipe cannot jump over a stroke.
    const steps = Math.max(1, Math.ceil(Math.hypot(x1 - x0, y1 - y0) / eraserRadius));
    // Only the strokes in the grid cells the sweep passes over (and the few too big for the grid).
    const near = new Set(a.big);
    for (let cx = Math.floor(left / CELL); cx <= Math.floor(right / CELL); cx++) {
      for (let cy = Math.floor(top / CELL); cy <= Math.floor(bottom / CELL); cy++) {
        for (const s of a.grid.get(cellKey(cx, cy)) || []) near.add(s);
      }
    }
    const gone = new Set();
    for (const s of near) {
      if (a.gone.has(s)) continue;
      const box = boxOf(s);
      if (box[0] > right || box[2] < left || box[1] > bottom || box[3] < top) continue;
      if (hitSweep(s, x0, y0, x1, y1, steps, eraserRadius)) gone.add(s);
    }
    if (!gone.size) return;
    for (const s of gone) {
      a.gone.add(s);
      a.pending.push(s);
    }
    strokes = strokes.filter(s => !gone.has(s));
  }

  // Erased strokes leave the page in batches, a few times a second, and not on every move: each
  // one that goes makes the browser redraw the ink and the note behind it where it was, and a sweep
  // across writing takes out dozens, mostly in the same place, which a batch redraws once.
  // The strokes are gone at once as far as the engine goes (undo, saving, hitting); only the
  // drawing of that waits, for the length of ERASE_BATCH at most.
  const ERASE_BATCH = 70; // ms
  function flushErased(a) {
    clearTimeout(a.flush);
    a.flush = 0;
    a.flushedAt = performance.now();
    for (const s of a.pending) elOf.get(s)?.remove();
    a.pending.length = 0;
  }
  function eraseSoon(a) {
    if (!a.pending.length || a.flush) return;
    const wait = ERASE_BATCH - (performance.now() - a.flushedAt);
    if (wait <= 0) flushErased(a);
    else a.flush = setTimeout(flushErased, wait, a);
  }

  // Which strokes are where, so that an erasing gesture looks only at the strokes near the eraser and
  // not at every stroke of the note on every move: a grid of CELL-sized squares of the page, each
  // listing the strokes whose box touches it. A stroke that would fill very many squares is kept apart.
  const CELL = 100;
  const cellKey = (cx, cy) => (cx + 1000) * 100000 + (cy + 1000);
  function indexStrokes(list) {
    const grid = new Map(), big = [];
    for (const s of list) {
      const box = boxOf(s);
      const [c0, r0, c1, r1] = box.map(v => Math.floor(v / CELL));
      if ((c1 - c0 + 1) * (r1 - r0 + 1) > 64) { big.push(s); continue; }
      for (let cx = c0; cx <= c1; cx++) {
        for (let cy = r0; cy <= r1; cy++) {
          const key = cellKey(cx, cy);
          if (grid.has(key)) grid.get(key).push(s);
          else grid.set(key, [s]);
        }
      }
    }
    return { grid, big };
  }

  // Throw away the gesture in progress without committing it.
  function discard() {
    const a = act;
    act = null;
    if (a.own) return a.own.cancel();
    if (a.pending) flushErased(a);
    if (a.path) a.path.remove();
    else if (strokes !== a.before) { strokes = a.before; render(); }
  }

  // The pointers that scroll, or with two, pinch: the last two to land (until one of them lifts).
  function members() {
    if (team.length < 2 || !team.every(id => pans.has(id))) team = [...pans.keys()].slice(-2);
    return team.map(id => pans.get(id));
  }

  // Centre of those pointers and, with two, the distance between them.
  function grip() {
    const pts = members();
    return {
      x: pts.reduce((sum, p) => sum + p.x, 0) / pts.length,
      y: pts.reduce((sum, p) => sum + p.y, 0) / pts.length,
      spread: pts.length > 1 ? Math.hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y) : 0,
    };
  }

  // The stylus has touched the page, so touches already on it belong to the writing hand: they stop
  // scrolling and zooming for as long as they stay down, and a stroke a finger had started is dropped.
  // (A hovering stylus changes nothing: people scroll with a finger while holding it close.)
  function dropPalms() {
    for (const [id, p] of pans) if (p.touch) pans.delete(id);
    noPress();
    endZoom();
    if (act && act.touch) discard();
    vel = null;
  }

  // Tell the app the two-finger gesture is over: once, however it ended.
  function endZoom() {
    if (!zooming) return;
    zooming = false;
    if (onZoomEnd) onZoomEnd();
  }

  // After a flick, keep scrolling and slow down, as touch scrolling does everywhere else.
  function coast() {
    let last = 0;
    const tick = now => {
      const dt = last ? Math.min(now - last, 50) : 16;
      last = now;
      scroller.scrollBy({ left: vel.x * dt, top: vel.y * dt, behavior: 'instant' });
      const slow = 0.998 ** dt;
      vel.x *= slow;
      vel.y *= slow;
      glide = Math.hypot(vel.x, vel.y) > 0.03 ? requestAnimationFrame(tick) : 0;
    };
    glide = requestAnimationFrame(tick);
  }

  function down(e) {
    const rubber = e.button === 5;   // the eraser end of a stylus
    if (e.button !== 0 && !rubber) return;   // otherwise primary button / pen tip / finger only
    const isTouch = e.pointerType === 'touch', isPen = e.pointerType === 'pen';
    if (isTouch && e.width > PALM_SIZE && e.height > PALM_SIZE) return;   // a flat hand: it joins nothing, and its later events are ignored
    if (isTouch) {
      for (const f of fingers.values()) f.solo = false;
      fingers.set(e.pointerId, { x: e.clientX, y: e.clientY, t: e.timeStamp, solo: fingers.size === 0 });
    }
    if (isPen) {
      penDown = true;
      lastContact = e.timeStamp;
      // Caught at once: a stylus that lands on the margin, or lifts over the toolbar, must still be heard lifting,
      // or penDown would stay set and every finger after it would be taken for a palm.
      try { surface.setPointerCapture(e.pointerId); } catch { /* synthetic or already-released pointer */ }
      dropPalms();
    } else if (isTouch && (penDown || e.timeStamp - lastContact < PALM_AFTER_PEN)) {
      // Lands while the stylus is writing or the instant it lifted: a palm. It joins no gesture,
      // so its later events are ignored for as long as it stays down.
      return;
    } else if (isTouch && act && act.touch) {
      // A second finger while one is drawing: that was the start of a two-finger pan or pinch.
      pans.set(act.id, { x: act.at[0], y: act.at[1], touch: true, live: true });
      discard();
    }
    cancelAnimationFrame(glide);
    scroller?.stop?.(isPen || fingerDraw); // a sheet still gliding is caught where it is (for the pen: within its edges), before anything is measured
    vel = null;
    noPress(); // a second touch is not a long press
    if (tool === 'hand' || (isTouch && (!fingerDraw || pans.size))) {
      // `live`: has travelled PAN_SLOP from where it landed (ox, oy). A resting touch must not nudge the page.
      pans.set(e.pointerId, { x: e.clientX, y: e.clientY, ox: e.clientX, oy: e.clientY, touch: isTouch, live: !isTouch });
      if (isTouch && onLongPress && fingers.size === 1 && !penDown) {
        const id = e.pointerId;
        press = setTimeout(() => {
          const p = pans.get(id);
          if (!p || p.live || pans.size !== 1 || act || penDown) return;
          const pt = toPoint({ clientX: p.x, clientY: p.y });
          if (pt) onLongPress(pt, p.x, p.y);
        }, LONG_PRESS_MS);
      }
      if (tool === 'hand') svg.style.cursor = 'grabbing';
    } else if (handlers[tool] && !rubber) {
      // Anywhere in the window, the margin included: a loop round ink at the sheet's edge starts off it.
      finish();
      const pt = toPoint(e);
      if (!pt) return;
      act = { id: e.pointerId, touch: isTouch, at: [e.clientX, e.clientY], own: handlers[tool] };
      act.own.down(pt);
    } else {
      if (!svg.contains(e.target)) return;   // ink starts on the sheet, not on the margin around it
      finish();   // a previous gesture whose pointerup got lost must not block this one
      const pt = toPoint(e);
      if (!pt) return;
      const base = { id: e.pointerId, touch: isTouch, at: [e.clientX, e.clientY] };
      if (tool === 'eraser' || rubber) {
        // The sheet stays where it is for the whole gesture, so it is measured once: asking again after
        // each stroke has gone would make the browser lay the whole note out again every time.
        act = { ...base, before: strokes, last: pt, box: svg.getBoundingClientRect(), gone: new Set(), pending: [], flush: 0, flushedAt: 0, ...indexStrokes(strokes) };
        eraseAlong(act, pt);
        eraseSoon(act);
      } else {
        // The flow pen follows pressure, when the stylus really reports it (0.5 is the "no sensor"
        // value): its points then carry it. Otherwise its width follows the speed of the hand.
        if (tool === 'flow' && isPen && e.pressure > 0 && e.pressure !== 0.5) pt.push(round2(e.pressure));
        const laser = tool === 'laser';   // drawn as a glow stroke, in its own group
        const stroke = { tool: laser ? 'glow' : tool, color, size, points: [pt] };
        // Kept on the stroke only where it says something, so most strokes stay as small as before.
        if (!laser && (opacity < 1 || tool === 'highlighter')) stroke.opacity = opacity;
        const path = makeEl(stroke, false);
        (laser ? beams : drawnOn(tool)).appendChild(path);
        act = { ...base, stroke, path, laser, tip: base.at, soft: base.at, kept: base.at };
        if (!laser) rest(act);
      }
    }
    showNib(e);   // the eraser's ring appears where it lands; a drawing tool's preview goes
    try { surface.setPointerCapture(e.pointerId); } catch { /* synthetic or already-released pointer */ }
    e.preventDefault();
  }

  function move(e) {
    if (e.pointerType === 'pen' && penDown) lastContact = e.timeStamp;
    showNib(e);
    const p = pans.get(e.pointerId);
    if (p) {
      if (!p.live && Math.hypot(e.clientX - p.ox, e.clientY - p.oy) >= PAN_SLOP) { p.live = true; noPress(); }
      const from = grip();
      p.x = e.clientX;
      p.y = e.clientY;
      // Nothing scrolls under a stroke in progress, or for a touch that has not really moved yet (a pinch
      // is on once either finger has: the other one's small steps count too). Nor does a finger left over from a pinch.
      const pair = members(), pinching = pair.length > 1;
      if (act || !scroller || !pair.includes(p) || (pinching ? !pair.some(q => q.live) || pair.every(q => q.spent) : !p.live || p.spent)) return;
      const to = grip();
      if (pinching) {
        // Two fingers pan and zoom in one step: the app zooms by the change in their spread and puts
        // the grabbed page point back under their centre. That point is named once, as the gesture
        // really starts (the first move past the slop), not re-read on every move: re-reading is
        // what let the page creep as rounding errors added up.
        if (onZoom && from.spread) {
          if (!zooming) grab = toPoint({ clientX: from.x, clientY: from.y });
          zooming = true;
          onZoom(to.spread / from.spread, to.x, to.y, grab);
        }
        vel = null;
        return;
      }
      const dx = from.x - to.x, dy = from.y - to.y;
      scroller.scrollBy({ left: dx, top: dy, behavior: 'instant' });
      const dt = vel ? e.timeStamp - vel.t : 0;
      if (!vel || dt > 0) vel = { x: dt ? (dx / dt + vel.x) / 2 : 0, y: dt ? (dy / dt + vel.y) / 2 : 0, t: e.timeStamp };
      return;
    }
    if (!act || act.id !== e.pointerId) return;
    const a = act;
    a.at = [e.clientX, e.clientY];
    if (a.own) {
      const pt = toPoint(e);
      if (pt) a.own.move(pt);
      return;
    }
    if (a.shape) {
      // Already made into a shape. Only a straight line still moves: its far end follows the tip, to be aimed.
      const from = a.shape.points[0], to = a.shape.kind === 'line' && toPoint(e);
      if (to) shapeTo(a, [from, aim(from, to)]);
      return;
    }
    const coalesced = e.getCoalescedEvents ? e.getCoalescedEvents() : [];
    const box = a.box || svg.getBoundingClientRect();
    const pts = a.path && a.stroke.points;
    for (const ev of coalesced.length ? coalesced : [e]) {
      if (!a.path) {
        const pt = toPoint(ev, box);
        if (pt) eraseAlong(a, pt);
        continue;
      }
      // The smoothed point moves towards the tip by a share of the gap that depends on how far the
      // tip just travelled, not on time: so a slow line is smoothed as much as a fast one, and a
      // tip at rest pulls nothing after it.
      const moved = Math.hypot(ev.clientX - a.tip[0], ev.clientY - a.tip[1]);
      if (!moved) continue;
      const share = 1 - Math.exp(-moved / smooth);   // all of it when smooth is 0
      a.tip = [ev.clientX, ev.clientY];
      if (a.rested && Math.hypot(a.tip[0] - a.rested[0], a.tip[1] - a.rested[1]) > HOLD_SLOP) rest(a);
      a.soft = [a.soft[0] + (a.tip[0] - a.soft[0]) * share, a.soft[1] + (a.tip[1] - a.soft[1]) * share];
      if (Math.hypot(a.soft[0] - a.kept[0], a.soft[1] - a.kept[1]) < MIN_STEP) continue;
      const pt = toPoint({ clientX: a.soft[0], clientY: a.soft[1] }, box);
      if (!pt) continue;
      a.kept = a.soft;
      const last = pts[pts.length - 1];
      if (last.length > 2) pt.push(round2(last[2] * PRESSURE_SMOOTH + ev.pressure * (1 - PRESSURE_SMOOTH)));
      pts.push(pt);
    }
    if (a.pending) eraseSoon(a);
    if (a.path) {
      // Drawn right up to the tip, so no gap shows between it and the trailing ink. That last
      // stretch is only for show until the smoothed point has passed over it.
      const reached = toTip(a, box), ahead = toGuess(e, a, box);
      // ponytail: rebuilds the stroke's whole path string per move, which grows with its length;
      // build it incrementally if strokes of several thousand points ever lag.
      setData(a.path, strokeData(a.stroke, false));
      if (ahead) pts.pop();
      if (reached) pts.pop();
    }
  }

  // pointerup, pointercancel and lostpointercapture all end the gesture. A cancelled stylus or mouse
  // stroke is kept; a cancelled finger stroke is dropped, because that is how the system reports a
  // touch it has decided was a palm (or the start of one of its own gestures).
  function end(e) {
    if (e.pointerType === 'pen') {
      penDown = false;
      lastContact = e.timeStamp;
    }
    noPress();
    const f = fingers.get(e.pointerId);
    let tapped = null;   // what a tap calls, once this lift has been fully noted: a callback that throws must not leave a finger on record
    if (f) {
      fingers.delete(e.pointerId);
      // A short, still touch by one finger is a tap; two of them close together are a double tap.
      // Not while fingers draw: there a tap is a dot.
      const tap = !fingerDraw && !penDown && f.solo && e.type === 'pointerup' && e.timeStamp - f.t < TAP_MS &&
        Math.hypot(e.clientX - f.x, e.clientY - f.y) < PAN_SLOP;
      const double = tap && lastTap && e.timeStamp - lastTap.t < DOUBLE_TAP_MS &&
        Math.hypot(e.clientX - lastTap.x, e.clientY - lastTap.y) < DOUBLE_TAP_DIST;
      lastTap = double ? null : tap ? { x: e.clientX, y: e.clientY, t: e.timeStamp } : lastTap;
      tapped = () => {
        if (double && onDoubleTap) onDoubleTap();
        if (tap && onTap) {
          const pt = toPoint(e);
          if (pt) onTap(pt);
        }
      };
    }
    if (pans.has(e.pointerId)) {
      // A two-finger gesture ends when either of its fingers lifts: the one still down must not
      // carry on as a scroll, or the page would slide and fling away as the hand leaves. It stays on
      // record, though, so that a finger landing next pinches with it: one pinch is rarely enough.
      const pinch = pans.size > 1 && members().includes(pans.get(e.pointerId));
      pans.delete(e.pointerId);
      if (pinch) for (const p of pans.values()) p.spent = true;
      if (pinch || !pans.size) endZoom();
      svg.style.cursor = CURSORS[tool];
      const flick = !pinch && vel && e.type === 'pointerup' && e.pointerType !== 'mouse' && e.timeStamp - vel.t < 60;
      if (scroller?.release) { // the app has the physics (a bounce at the edges): it is told once the last finger is up
        if (!pans.size) scroller.release(flick ? vel : null);
        vel = null;
      } else if (flick) coast();
      else vel = null;
    }
    if (act && act.id === e.pointerId) {
      if (act.touch && e.type === 'pointercancel') discard();
      else finish();
      nib.style.display = 'none';   // the eraser's ring goes with the gesture...
      showNib(e);                   // ...unless a stylus or mouse is still hovering there
    }
    if (tapped) tapped();
  }

  surface.addEventListener('pointerdown', down);
  surface.addEventListener('pointermove', move);
  // Not while erasing: capturing the pointer for a gesture counts as it leaving the svg.
  svg.addEventListener('pointerleave', () => { if (!act || act.path) nib.style.display = 'none'; });
  for (const type of ['pointerup', 'pointercancel', 'lostpointercapture']) surface.addEventListener(type, end);

  function step(from, to) {
    finish();
    if (!from.length) return;
    to.push({ strokes, items });
    ({ strokes, items } = from.pop());
    render();
    changed();
  }

  return {
    setTool(name) {
      if (!CURSORS[name]) return;
      tool = name;
      svg.style.cursor = CURSORS[name];
    },
    setFingerDraw(on) { fingerDraw = !!on; },
    setEraserSize(radius) { if (+radius > 0) eraserRadius = +radius; },   // page px
    setColor(cssColor) { if (cssColor) color = String(cssColor); },
    setSize(n) { if (+n > 0) size = +n; },
    setOpacity(n) { if (+n > 0 && +n <= 1) opacity = +n; },
    // How far the ink trails the tip, in screen px (see SMOOTH): 0 is none, the line goes exactly where the tip went.
    setStability(n) { if (+n >= 0) smooth = +n; },
    // How long the tip must rest for a stroke to be made into a shape, in ms. (The checks shorten it.)
    setHold(ms) { if (+ms > 0) hold = +ms; },
    undo: () => step(undoStack, redoStack),
    redo: () => step(redoStack, undoStack),
    canUndo: () => undoStack.length > 0,
    canRedo: () => redoStack.length > 0,
    // The undo and redo steps, to put back with setHistory: a tab keeps its own while another note is open.
    // (A step is never altered once made, so copies of the two lists are enough.)
    getHistory: () => ({ undo: undoStack.slice(), redo: redoStack.slice() }),
    setHistory({ undo, redo }) {
      undoStack.splice(0, undoStack.length, ...undo);
      redoStack.splice(0, redoStack.length, ...redo);
    },
    clear() {
      finish();
      if (!strokes.length) return;
      const prev = strokes;
      strokes = [];
      render();
      commit(strokes, prev);
    },
    // The gestures of the tool called `name` ('lasso', 'text') go to `handler`, as page points: down(point)
    // when a pointer that may draw lands, move(point) as it goes, then up() when it lifts, or cancel() if
    // it turns out to have been a palm or the start of a pinch.
    setHandler(name, handler) { handlers[name] = handler; },
    setLasso(handler) { handlers.lasso = handler; },
    /** The element that draws a committed stroke: to show a change to it (a move, say) before it is made. */
    elementOf: pathOf,
    // Put `next` in place of the strokes (and `nextItems` in place of the items, if given), as one undo
    // step: for a change made to them from outside. Neither is ever altered: a changed one is a new
    // object in the new list, the others are the same ones.
    replace(next, nextItems = items) {
      finish();
      const prev = strokes, prevItems = items;
      strokes = next.slice();
      items = nextItems.slice();
      render();
      commit(strokes, prev, prevItems);
    },
    load(list, itemList = []) {
      if (act && act.path) act.path.remove();   // drop any half-drawn stroke
      act = null;
      beams.replaceChildren();   // and any laser line still fading
      strokes = normalise(list);
      items = itemList.slice();
      undoStack.length = redoStack.length = 0;
      render();
    },
    // The page under the ink grew or shrank at `fromY` (a page or a gap went in, or came out): every
    // stroke that begins at or below it moves by `dy` to stay on what it was written on. Not an undo
    // step, and the history moves too: an undo afterwards must not put ink back where it used to be.
    shift(fromY, dy) {
      finish();
      const moved = new Map();   // a stroke is one object in every snapshot it is in, and stays one
      const move = s => {
        if (!dy || s.points.some(p => p[1] < fromY)) return s;   // it begins above: it stays
        if (!moved.has(s)) moved.set(s, { ...s, points: s.points.map(([x, y, ...rest]) => [x, round2(y + dy), ...rest]) });
        return moved.get(s);
      };
      const lower = it => {   // an item, likewise: it stays if its top is above
        if (!dy || it.y < fromY) return it;
        if (!moved.has(it)) moved.set(it, { ...it, y: round2(it.y + dy) });
        return moved.get(it);
      };
      strokes = strokes.map(move);
      items = items.map(lower);
      for (const stack of [undoStack, redoStack]) stack.forEach((e, i) => { stack[i] = { strokes: e.strokes.map(move), items: e.items.map(lower) }; });
      render();
      changed();
    },
    getStrokes,
    getItems: () => items.slice(),
    /** A stroke or an erase is being made right now. */
    busy: () => penDown || !!act,
  };
}
