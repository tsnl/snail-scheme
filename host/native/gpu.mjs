// The `Gpu` capability on Node: the device is wgpu's, the WebGPU
// implementation Firefox and Deno use, in this process through the
// repository's own binding, crates/snail-scheme-gpu. That is a Node addon,
// which the builder compiles for the machine it builds on and ships in a
// program's package beside this file as snail-scheme-gpu.node
// (src/snail/shell/project/build.sld, "Node packages"). The addon answers
// the imports host/browser/gpu.mjs answers on a page, with the same
// meaning, reading each descriptor's staged fields itself and holding the
// program's objects by id. This file turns the program's staged Bytes into
// views of its memory, keeps the strings and bytes a program reads a
// scalar at a time, waits in the program's tasks (`settle`), and draws the
// device's timeline into a trace. The addon loads at the program's first
// `request-device`, so a program that never asks needs none. A release
// build's device runs its shaders unchecked (doc/book/graphics/plan.md,
// "WebGPU on Node").
//
// A browser decodes images and Node does not, so `decode-image` is npm's
// @napi-rs/canvas package (github.com/Brooooooklyn/canvas), a 2D canvas
// over Skia, which the repository's package.json pins and `npm ci`
// installs, which a Node build's package depends on when its program may
// ask for a device, and which loads at the program's first decode. It
// reads what a browser reads, JPEG, PNG, WebP, GIF and AVIF among them,
// and decodes off the program's thread, so several images decode at once
// while the program's tasks go on; only reading a decoded image's texels
// holds that thread.
import {createRequire} from 'node:module';
import {byteSnapshot, byteView} from '../browser/load.mjs';
import {span, spansLater, traced, tracing} from '../browser/trace.mjs';

// `program` gives the running program, whose memory holds staged Bytes;
// `tasks` are its tasks; `release` is whether its package is a release
// build's. Node has no canvas, so the program has no screen, and its own
// targets are rgba8unorm, which reads back as a PNG's bytes.
export function nodeGpu(program, tasks, {release = false} = {}) {
  const memory = () => program().exports.memory;
  const view = address => byteView(memory(), address);
  let host = null, waiter = null, reply = [], held = new Uint8Array(), decoded = null;
  const answer = text => { reply = [...text]; return reply.length; };

  // A wait settles as the device is polled. Polling at each turn of
  // Node's loop answers a short wait within microseconds; past a
  // millisecond a thread of Node's pool blocks until the device is idle
  // instead, so a long wait holds no core. Handing every wait to the pool
  // would cost two wake-ups across threads each time, about 110 μs on an
  // idle machine where the device took 10.
  const settle = async wait => {
    const start = performance.now();
    for (host.check(); !host.settled(wait); host.check()) {
      if (performance.now() - start < 1) await new Promise(setImmediate);
      else await waiter.block();
    }
  };
  const waited = (ticket, name, operation, deliver) => {
    const start = performance.now();
    tasks.start(Number(ticket), async () => {
      const result = await operation();
      if (name) span('wait', name, start);
      return result;
    }, deliver);
  };

  // The device's times count from an origin of their own. A pass starts
  // no earlier than its submit, so its times are placed as early on the
  // program's clock as they can be with no submit so far after its pass,
  // as a page places them (host/browser/gpu.mjs, "The device's timeline").
  let offset = -Infinity;
  const timeline = (passes, submitted) => {
    if (!passes.length) return;
    offset = Math.max(offset, submitted - Math.min(...passes.map(pass => pass.begin)));
    for (const {name, begin, end} of passes) span('gpu', name, begin + offset, end + offset);
  };

  async function opened() {
    try {
      host = await createRequire(import.meta.url)('./snail-scheme-gpu.node').open(release);
    } catch (error) {
      console.error(`no WebGPU device: ${error.message}`);
      return 1;
    }
    waiter = host.waiter();
    if (tracing) host.trace();
    return 0;
  }

  const imports = {
    // A host without the baseline answers 1, which the program reports.
    'start-device': ticket => waited(ticket, null, opened, status => status),
    'finish-device': ticket => tasks.finish(Number(ticket)),
    // Waits until the device has done the work submitted so far.
    'start-done': ticket => waited(ticket, 'gpu done', () => settle(host.startDone()), () => 0),
    'finish-done': ticket => tasks.finish(Number(ticket)),
    'device-format': () => answer('rgba8unorm'),
    'device-features': () => answer(host.features()),
    'storage-binding-size': () => host.storageBindingSize(),
    'reply-scalar': index => reply[index].codePointAt(0),
    create: (kind, address) => host.create(kind, view(address)),
    'create-view': (texture, address) => host.createView(texture, view(address)),
    // At the next submit a buffer or texture frees its memory; any other
    // object is forgotten.
    destroy: id => host.destroy(id),
    'write-buffer': (id, offset, address) => host.writeBuffer(id, offset, view(address)),
    'write-texture': (id, mip, x, y, layer, bytesPerRow, width, height, address) =>
      host.writeTexture(id, mip, x, y, layer, bytesPerRow, width, height, view(address)),
    'start-read': (ticket, id, offset, size) => waited(ticket, 'gpu read', async () => {
      const wait = host.startRead(id, offset, size);
      await settle(wait);
      return host.take(wait);
    }, read => { held = read; return read.length; }),
    'finish-read': ticket => tasks.finish(Number(ticket)),
    'read-byte': index => held[index],
    // The decoded texture is held until the program keeps it; bytes that
    // are no image the host decodes answer a width of 0.
    'start-decode'(ticket, usage, address) {
      const encoded = byteSnapshot(memory(), address);
      waited(ticket, 'decode image', async () => {
        const image = await nodeImage(encoded);
        return image && {...image, id: host.imageTexture(image.width, image.height, usage, image.texels)};
      }, image => { decoded = image; return image?.width ?? 0; });
    },
    'finish-decode': ticket => tasks.finish(Number(ticket)),
    'decoded-height': () => decoded.height,
    'keep-decoded'() { const {id} = decoded; decoded = null; return id; },
    encoder: () => host.encoder(),
    'copy-buffer': (...a) => host.copyBuffer(...a),
    'copy-texture-to-buffer': (...a) => host.copyTextureToBuffer(...a),
    'copy-texture': (...a) => host.copyTexture(...a),
    // A pass's attachments come first, each its view, load and store, and
    // then its timestamp writes, if any.
    'pass-color': (...a) => host.passColor(...a),
    'pass-no-color': () => host.passNoColor(),
    'pass-depth': (...a) => host.passDepth(...a),
    'pass-timestamps': (...a) => host.passTimestamps(...a),
    'begin-pass': encoder => host.beginPass(encoder),
    'set-pipeline': (pass, pipeline) => host.setPipeline(pass, pipeline),
    'set-bind-group': (pass, index, group) => host.setBindGroup(pass, index, group),
    'set-vertex-buffer': (...a) => host.setVertexBuffer(...a),
    'set-index-buffer': (...a) => host.setIndexBuffer(...a),
    'set-scissor': (...a) => host.setScissor(...a),
    draw: (...a) => host.draw(...a),
    'draw-indexed': (...a) => host.drawIndexed(...a),
    'draw-indexed-indirect': (...a) => host.drawIndexedIndirect(...a),
    'end-pass': pass => host.endPass(pass),
    'begin-compute': encoder => host.beginCompute(encoder),
    'set-compute-pipeline': (pass, pipeline) => host.setComputePipeline(pass, pipeline),
    'set-compute-bind-group': (pass, index, group) => host.setComputeBindGroup(pass, index, group),
    dispatch: (pass, x, y, z) => host.dispatch(pass, x, y, z),
    'dispatch-indirect': (...a) => host.dispatchIndirect(...a),
    'end-compute': pass => host.endCompute(pass),
    'resolve-queries': (...a) => host.resolveQueries(...a),
    finish: encoder => host.finish(encoder),
    'queue-buffer': commands => host.queueBuffer(commands),
    // While the run is traced, a submit answers the wait for its passes'
    // times, which become spans once the device has done them.
    submit() {
      const submitted = performance.now();
      const times = traced('gpu submit', () => host.submit());
      if (times) spansLater(settle(times).then(() => timeline(host.takeTimes(times), submitted)));
    },
    'current-texture'() { throw new Error('this host has no screen: draw into a texture of your own'); },
    'current-width': () => 0,
    'current-height': () => 0,
  };
  return {imports};
}

// An encoded image's width, height and texels as the canvas decodes it,
// and as a page's are, texel for texel: turned as its EXIF orientation
// says, eight bits a channel, with straight alpha. The image is drawn on a
// canvas to be read, and a canvas keeps each color multiplied by its alpha
// as a page's bitmap does, so the two round a color that is not opaque
// alike. Bytes the canvas decodes no image from answer null. Node keeps
// the package once it is loaded, so each decode imports it.
async function nodeImage(encoded) {
  const {loadImage, createCanvas} = await import('@napi-rs/canvas');
  const image = await loadImage(encoded).catch(() => null);
  if (!image) return null;
  const {width, height} = image;
  const context = createCanvas(width, height).getContext('2d');
  context.drawImage(image, 0, 0);
  const {data} = context.getImageData(0, 0, width, height);
  return {width, height, texels: new Uint8Array(data.buffer, data.byteOffset, data.byteLength)};
}
