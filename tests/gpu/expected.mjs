// Readbacks shared by the browser and Node integration programs. The page
// also tests its canvas and fetch, and Node runs the full training loop.
// The values are SwiftShader's, the software device of headless
// Chromium. A GPU may round a texel by a step, or a half float in its
// last place, so the lines `slack` names may stray that far in each
// number; every other line must be exact.
import assert from 'node:assert/strict';

export const pageLines = [
  'target: 255 0 0 255 255 0 0 255 255 0 0 255 255 0 0 255',
  'image: 255 0 0 255 0 255 0 255',
  'again: 255 0 0 255 255 0 0 255 255 0 0 255 255 0 0 255',
];

export const deviceLines = [
  'forward: opaque, masked camera and cascade depth, sorted blend, indirect occlusion and float-to-BGRA presentation',
  'decoded: 255 0 0 255 0 255 0 255',
  // Two tiles at an exposure of 0.6: one glowing red, its own color, so
  // 0.6 under the neutral curve's knee is 153; one white in the furnace,
  // a little darker for the light its surface reflects instead.
  'scene: 153 0 0 255 153 0 0 255 149 149 149 255 149 149 149 255',
  // The same light through Hable's curve and sRGB encoding: the red
  // tile's 0.6 is 159, as the curve computed by hand gives.
  'filmic: 159 0 0 255 159 0 0 255 158 158 158 255 158 158 158 255',
  'photographic: 194 15 15 255 194 15 15 255 193 193 193 255 193 193 193 255',
  'squares: 1 4 9 16 10000',
  'water normals: 1 1 1 1',
  // An exclusive scan of i mod 3 over three levels of tiles, checked at
  // every index; a stable sort of 5,000 keys; and splats: red at the
  // left, green over red at the center, blue over red's edge at the
  // right, faint green above, until turning the red one's transform
  // stands it up.
  'scan: 0 0 1 3 510 511 513 262143 299998 all',
  'sort: paired sorted stable permutation',
  'splats: 96 2 0 255 40 209 0 255 8 0 219 255 0 2 0 255',
  'turned: 0 2 0 255 40 209 0 255 0 0 219 255 96 2 0 255',
  // The same splats drawn by the training renderer, which blends in
  // floats, agree with the quads within the same slack.
  'viewed splats: 96 2 0 255 40 209 0 255 8 0 219 255 0 2 0 255',
  'viewed turned: 0 2 0 255 40 209 0 255 0 0 219 255 96 2 0 255',
  'timed: a render pass between 0 and 1 seconds',
];

// Each tensor sink against the CPU, with and without fusion, and Adam
// fitting a line in 1,000 steps.
export const tensorLines = [
  'tensor: 36 sinks agree',
  'fused tensor: 36 sinks agree',
  'matmul: 6 sinks agree in each blocking and as swept',
  'profiled: a time for each step, between 0 and 1 seconds',
  'swapped: 5 7 6 8 / 1 2 3 4 / 1 2 3 4',
  'assigned: 9',
  'bound: 2 4 6 8 / 2 3 4 5',
  'fitted: from above 1 to below 1e-4, b 1.0',
];

// Halves, which Node's device computes and a page's may not: each
// operation on them, and products of them in each blocking.
export const halfLines = [
  'halves: 26 sinks agree',
  'half matmul: 6 sinks agree in each blocking and as swept',
];

export const splatLines = [
  'splat forward: blends as the paper does, for training and for viewing',
  'shared fill: #t',
  'splat tile ranges: 0 2 2 3 3 4',
  'ssim: mean agrees, x agrees, y agrees',
  // Densification clones a small gaussian, splits a large one and
  // prunes a faint one, the kept first and the new after them; with room
  // for one row, it clones and leaves the large one whole.
  'densify: live 1 1 1 1 1 0 0 0 (5), kept then cloned, two children 1.6 times smaller',
  'room: live 1 1 1 1 (4), cloned, the large one kept whole',
];

// Every param's gradient of L1 and D-SSIM against central differences,
// and Adam fitting a cloud to a rendered one.
export const trainingLines = [
  'splat gradients: means agree, scales agree, rotations agree, opacities agree, dc agree, degree1 agree, degree2 agree, degree3 agree',
  'splat fit: the loss falls by more than four times',
];

// The page's own first bytes, and the server's 404 for a file it lacks.
export const fetchedLine = 'fetched: <!doctype 404 fetching missing.bin';

const slack = {scene: 2, filmic: 2, photographic: 2, splats: 2, turned: 2, 'viewed splats': 2, 'viewed turned': 2};

// The printed lines, each as its expected line says.
export function assertLines(printed, expected) {
  assert.equal(printed.length, expected.length, `printed:\n${printed.join('\n')}`);
  printed.forEach((line, index) => assert.ok(agrees(line, expected[index]), `printed ${line}\nexpected ${expected[index]}`));
}

function agrees(line, expected) {
  const allowed = slack[expected.slice(0, expected.indexOf(':'))] ?? 0;
  const words = line.split(' '), wanted = expected.split(' ');
  return words.length === wanted.length && words.every((word, index) => word === wanted[index]
    || Math.abs(Number(word) - Number(wanted[index])) <= allowed);
}
