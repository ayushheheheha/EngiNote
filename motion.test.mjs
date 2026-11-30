// node motion.test.mjs: the arithmetic of a note stretched past its edge and let go (motion.js).
import assert from 'node:assert/strict';
import { rubber, unrubber, stretched, unstretched, coast, softZoom } from './motion.js';

for (const x of [0, 1, -7, 120, -500, 3000]) assert.ok(Math.abs(unrubber(rubber(x, 800), 800) - x) < 1e-6, `rubber and back: ${x}`);
assert.ok(rubber(100, 800) < 100 && rubber(100, 800) > 0, 'past an edge the sheet follows less than the finger');
assert.ok(rubber(1e9, 800) < 800, 'and never further than the window');
assert.equal(stretched(50, [0, 100], 800), 50);
assert.ok(Math.abs(unstretched(stretched(160, [0, 100], 800), [0, 100], 800) - 160) < 1e-6);

// Let go, frame by frame, at 60 frames a second.
function run(x, v, bounds) {
  let rest = false, frames = 0, low = x, high = x;
  while (!rest && frames < 600) {
    [x, v, rest] = coast(x, v, bounds, 16.7);
    low = Math.min(low, x); high = Math.max(high, x); frames++;
  }
  return { x, rest, frames, low, high };
}
let r = run(500, -2, [-5000, 1000]); // a flick in open water: slows and stops
assert.ok(r.rest && r.x < 0 && r.x > -700, `flick: ${r.x}`);
r = run(1080, 0, [0, 1000]); // held past the edge and let go: back to it, no swing to the other side of it
assert.ok(r.rest && r.x === 1000 && r.low >= 999.9 && r.frames < 60, `spring back: ${JSON.stringify(r)}`);
r = run(900, 3, [0, 1000]); // flung into the edge: a little past, then back
assert.ok(r.rest && r.x === 1000 && r.high > 1020 && r.high < 1150, `bounce: ${JSON.stringify(r)}`);
r = run(-60, 0, [0, 0]); // a sheet that has no room to scroll
assert.ok(r.rest && r.x === 0, `short note: ${JSON.stringify(r)}`);
r = run(1200, -1, [0, 1000]); // let go past the edge, moving back
assert.ok(r.rest && r.x <= 1000 && r.x >= 0, `return with speed: ${r.x}`);

assert.equal(softZoom(1, .25, 3), 1);
assert.ok(softZoom(4, .25, 3) > 3 && softZoom(4, .25, 3) < 3.3);
assert.ok(softZoom(.1, .25, 3) < .25 && softZoom(.1, .25, 3) > .19);
console.log('motion: all checks pass');
