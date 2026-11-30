// motion.js: how things move. Screens give way to one another, lists close up their gaps, and a note
// under a finger stretches past its edge and springs back, as in an iPad app. Moving things is done with
// Web Animations on `transform` and `opacity` only (never on an individual translate/scale: the iPad drops
// a transform that shares an element with one, see the note on that in the project memory).
//
// Nothing here may get in the way: with "reduce motion" on, or a browser without Web Animations or linear()
// easing, things simply change, as they did before.

/** A damped spring as a CSS linear() easing: it runs 0 to 1 over the whole duration, a few percent past 1, and comes
    to rest. `damping` 1 would never overshoot; a lower one rings more. */
export function spring(damping = 0.72, steps = 36) {
  const w = 6.5, wd = w * Math.sqrt(1 - damping * damping);
  const at = t => 1 - Math.exp(-damping * w * t) * (Math.cos(wd * t) + (damping * w / wd) * Math.sin(wd * t));
  const points = [];
  for (let i = 0; i < steps; i++) points.push(at(i / steps).toFixed(4));
  points.push('1');
  return `linear(${points.join(', ')})`;
}
const SPRING = spring();
/** Quick off the mark and long to settle, with no overshoot: for whatever slides or glides. */
export const SOFT = 'cubic-bezier(.22, .85, .25, 1)';
const SUPPORTED = typeof CSS !== 'undefined' && CSS.supports?.('transition-timing-function', 'linear(0, 1)');

/** Whether anything is to move at all. */
export const moves = () => SUPPORTED && typeof Element.prototype.animate === 'function' && !matchMedia('(prefers-reduced-motion: reduce)').matches;

// An animation as a promise that always comes true: finished, or cut short.
const done = animations => Promise.all(animations.map(a => a.finished.catch(() => {})));

// The transform that lays `to` (a box where something now is) over `from` (a box elsewhere): same middle, same width.
const over = (from, to) => `translate(${from.left + from.width / 2 - (to.left + to.width / 2)}px, ${from.top + from.height / 2 - (to.top + to.height / 2)}px) scale(${Math.max(0.05, from.width / to.width)})`;
const seen = box => box && box.width > 0 && box.height > 0 && box.bottom > 0 && box.right > 0 && box.top < innerHeight && box.left < innerWidth;

/* ---------- Screens ---------- */

/** `el` (the screen being opened, already visible) grows out of `from`, a DOMRect (the card tapped), or, with none,
    rises a little out of the middle. `under`: the screen it covers, which falls back a little. */
export function zoomIn(el, from, under) {
  if (!moves()) return Promise.resolve();
  const to = el.getBoundingClientRect();
  if (!to.width || !to.height) return Promise.resolve();
  const all = [
    el.animate([{ transform: seen(from) ? over(from, to) : 'scale(.94)' }, { transform: 'none' }], { duration: 520, easing: SPRING }),
    el.animate([{ opacity: 0 }, { opacity: 1 }], { duration: 160, easing: 'ease-out' }),
  ];
  if (under) all.push(under.animate([{ transform: 'none', opacity: 1 }, { transform: 'scale(.95)', opacity: .5 }], { duration: 420, easing: SOFT, fill: 'forwards' }));
  return done(all).then(() => { for (const a of all) a.cancel(); });
}

/** The way back: `el` shrinks into `into` (its card), or sinks away, while `under` comes forward again.
    Returns { finished, finish() }: finish() ends it at once. `end` is called once, either way. */
export function zoomOut(el, into, under, end) {
  let over_ = false, all = [];
  const finish = () => {
    if (over_) return;
    over_ = true;
    end(); // first: `el` is put away while it is still held, faded out, at the end of its way
    for (const a of all) a.cancel();
  };
  const from = el.getBoundingClientRect();
  if (!moves() || !from.width) { finish(); return { finished: Promise.resolve(), finish }; }
  all = [
    el.animate([{ transform: 'none' }, { transform: seen(into) ? over(into, from) : 'scale(.9)' }], { duration: 420, easing: SOFT, fill: 'forwards' }),
    el.animate([{ opacity: 1 }, { opacity: 1, offset: .35 }, { opacity: 0 }], { duration: 400, easing: 'ease-out', fill: 'forwards' }),
  ];
  if (under) all.push(under.animate([{ transform: 'scale(.95)', opacity: .5 }, { transform: 'none', opacity: 1 }], { duration: 420, easing: SOFT }));
  return { finished: done(all).then(finish), finish };
}

/* ---------- Things that come, go and change places ---------- */

/** `el` arrives: from `from` (a transform), fading in. `n`: its place in a row of arrivals, each a little after the last. */
export function enter(el, { from = 'translateY(14px) scale(.96)', n = 0, duration = 380 } = {}) {
  if (!moves()) return Promise.resolve();
  return done([el.animate([{ opacity: 0, transform: from }, { opacity: 1, transform: 'none' }], { duration, delay: Math.min(n, 12) * 22, easing: SOFT, fill: 'backwards' })]);
}

/** `el` leaves, towards `to`. It stays as it ended (so the caller can take it away unseen); `undo()` brings it back. */
export function leave(el, { to = 'scale(.9)', duration = 180 } = {}) {
  if (!moves()) return Object.assign(Promise.resolve(), { undo() {} });
  const a = el.animate([{ opacity: 1, transform: 'none' }, { opacity: 0, transform: to }], { duration, easing: 'ease-in', fill: 'forwards' });
  return Object.assign(done([a]), { undo: () => a.cancel() });
}

/** `change()` moves some of `els` to new places: each is then shown gliding from where it was to where it now is. */
export function flip(els, change) {
  const was = moves() ? els.map(el => el.getBoundingClientRect()) : null;
  change();
  if (!was) return;
  els.forEach((el, i) => {
    const from = was[i], to = el.getBoundingClientRect();
    if (!from.width || !to.width || (!seen(from) && !seen(to))) return;
    const dx = from.left - to.left, dy = from.top - to.top;
    if (Math.abs(dx) < 1 && Math.abs(dy) < 1) return;
    el.animate([{ transform: `translate(${dx}px, ${dy}px)` }, { transform: 'none' }], { duration: 420, easing: SOFT });
  });
}

/** Make `box`'s children exactly `nodes`, in that order. A node already there is left in place where it can be (a frame
    inside it is not loaded again). With `animate`, the ones that stay glide to their new places and new ones arrive. */
export function arrange(box, nodes, animate = true) {
  const stayed = nodes.filter(n => n.parentNode === box);
  const change = () => {
    const keep = new Set(nodes);
    for (const el of [...box.children]) if (!keep.has(el)) el.remove();
    nodes.forEach((el, i) => { if (box.children[i] !== el) box.insertBefore(el, box.children[i] ?? null); });
  };
  if (!animate) return change();
  flip(stayed, change);
  const old = new Set(stayed);
  let n = 0;
  for (const el of nodes) if (!old.has(el) && seen(el.getBoundingClientRect())) enter(el, { n: n++ });
}

/* ---------- A note under a finger: past its edge, and back ---------- */

const GIVE = 0.55; // how readily a sheet follows the finger past its edge (iOS uses this)

/** How far a sheet shows past an edge when the finger has taken it `over` px past, in a window `size` px long: less and less, never all the way. */
export const rubber = (over, size) => Math.sign(over) * (1 - 1 / (Math.abs(over) * GIVE / size + 1)) * size;
/** The other way: how far past the finger must have taken it for it to show `shown` px past. */
export const unrubber = (shown, size) => Math.sign(shown) * (1 / (1 - Math.min(Math.abs(shown) / size, 0.999)) - 1) * size / GIVE;
/** A position `x` that may lie past the bounds [low, high] of a window `size` px long, as it is shown. */
export const stretched = (x, [low, high], size) => (x < low ? low + rubber(x - low, size) : x > high ? high + rubber(x - high, size) : x);
export const unstretched = (x, [low, high], size) => (x < low ? low + unrubber(x - low, size) : x > high ? high + unrubber(x - high, size) : x);

const FRICTION = 0.998; // of its speed a flung sheet keeps from one ms to the next
const STIFF = 0.013;    // per ms: the pull of an edge on a sheet past it (critically damped: it comes back without a second swing)

/** One frame (`dt` ms) of a sheet let go: position `x`, speed `v` px/ms, bounds [low, high]. Returns [x, v, atRest]. */
export function coast(x, v, [low, high], dt) {
  for (let left = dt; left > 0; left -= 4) {
    const h = Math.min(4, left), past = x < low ? x - low : x > high ? x - high : 0;
    if (past) {
      v += (-STIFF * STIFF * past - 2 * STIFF * v) * h;
      x += v * h;
      if (past < 0 ? x >= low && v <= 0.02 : x <= high && v >= -0.02) { x = past < 0 ? low : high; v = 0; } // home
    } else {
      v *= FRICTION ** h;
      x += v * h;
    }
  }
  const past = x < low ? low - x : x > high ? x - high : 0;
  if (Math.abs(v) < 0.02 && past < 0.5) return [Math.min(high, Math.max(low, x)), 0, true];
  return [x, v, false];
}

/** A zoom `z` past the limits is shown giving only a little. */
export const softZoom = (z, min, max) => (z > max ? max * (z / max) ** 0.25 : z < min ? min * (z / min) ** 0.25 : z);
