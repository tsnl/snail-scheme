// Node's streams for (snail core io): files by their descriptors, and the
// standard streams. A read or write waits in Node's asynchronous file
// system, on libuv's threads, and never holds up the event loop, where
// the program's other tasks run. A file operation asked while no other
// task is live holds up none, so it is done at once, which spares a
// compile its trips to those threads (`alone`). Standard input is Node's
// own stream, so a read still waiting when the program ends keeps nothing
// alive.
//
// A stream runs its operations one at a time, in the order they were
// asked, so the bytes of two tasks' writes never interleave. A failure
// carries its code and Node's description of it, without the path, which
// the program knows.

import {close, closeSync, fstat, fstatSync, open, openSync, read, readFileSync, readSync, write, writeFile, writeFileSync, writeSync} from 'node:fs';
import {getSystemErrorMessage} from 'node:util';

const badDescriptor = () => Object.assign(new Error('bad file descriptor'), {code: 'EBADF'});
const tooLarge = () => Object.assign(new Error('the file is larger than the limit'), {code: 'EFBIG'});
const described = error => typeof error.errno === 'number'
  ? Object.assign(new Error(getSystemErrorMessage(error.errno)), {code: error.code})
  : error;

// One call of Node's callback API, as a promise that fails described.
const called = (operation, ...args) => new Promise((resolve, reject) =>
  operation(...args, (error, value) => error ? reject(described(error)) : resolve(value)));

// One call of Node's synchronous API, which fails described.
function now(operation, ...args) {
  try { return operation(...args); }
  catch (error) { throw described(error); }
}

// A standard stream may be a non-blocking pipe, which refuses a write
// while it is full. Waiting a moment and asking again keeps the output
// whole, as a blocking write would.
async function patiently(operation) {
  for (;;) {
    try { return await operation(); }
    catch (error) {
      if (error.code !== 'EAGAIN') throw error;
      await new Promise(resolve => setTimeout(resolve, 1));
    }
  }
}

async function writeAll(fd, bytes) {
  for (let offset = 0; offset < bytes.length;)
    offset += await patiently(() => called(write, fd, bytes, offset, bytes.length - offset, null));
}

// A whole file, in as few trips to libuv's threads as it takes: its
// status asked beside the first read, then reads until the size it had,
// or the end. A file past `limit` bytes fails, unless the limit is -1.
// Nothing waits for the close.
async function readWhole(path, limit) {
  const fd = await called(open, path, 'r');
  const over = total => limit >= 0 && total > limit;
  try {
    const [status, first] = await Promise.all([called(fstat, fd), readSome(fd, 65536)]);
    if (over(status.size) || over(first.length)) throw tooLarge();
    const chunks = [first];
    let total = first.length;
    while (first.length && !(status.isFile() && total >= status.size)) {
      const chunk = await readSome(fd, Math.max(65536, status.size - total));
      if (!chunk.length) break;
      chunks.push(chunk);
      total += chunk.length;
      if (over(total)) throw tooLarge();
    }
    return chunks.length === 1 ? first : Buffer.concat(chunks);
  } finally { close(fd, () => {}); }
}

// The same at once, with the size checked before the bytes are read.
function readWholeNow(path, limit) {
  const fd = now(openSync, path, 'r');
  try {
    if (limit >= 0 && now(fstatSync, fd).size > limit) throw tooLarge();
    const bytes = now(readFileSync, fd);
    if (limit >= 0 && bytes.length > limit) throw tooLarge();
    return bytes;
  } finally { closeSync(fd); }
}

async function readSome(fd, maximum) {
  const bytes = new Uint8Array(maximum);
  const count = await called(read, fd, bytes, 0, maximum, null);
  return bytes.subarray(0, count);
}

// The same operations at once, for a file.
function readSomeNow(fd, maximum) {
  const bytes = new Uint8Array(maximum);
  return bytes.subarray(0, now(readSync, fd, bytes, 0, maximum, null));
}

function writeAllNow(fd, bytes) {
  for (let offset = 0; offset < bytes.length;)
    offset += now(writeSync, fd, bytes, offset, bytes.length - offset, null);
}

// ---- Standard input ----

// The next bytes Node's stream holds, at most `maximum`, waiting for some
// when it holds none. What is past `maximum` goes back for the next read.
function standardInput() {
  const input = process.stdin;
  let failure = null, ended = false, waiting = null;
  const wake = () => { const attempt = waiting; waiting = null; attempt?.(); };
  input.on('readable', wake);
  input.on('end', () => { ended = true; wake(); });
  input.on('error', error => { failure = described(error); wake(); });
  return maximum => new Promise((resolve, reject) => {
    const attempt = () => {
      if (failure) return reject(failure);
      const chunk = input.read();
      if (chunk === null) {
        if (ended) resolve(new Uint8Array());
        else waiting = attempt;
        return;
      }
      if (chunk.length > maximum) input.unshift(chunk.subarray(maximum));
      resolve(chunk.subarray(0, maximum));
    };
    attempt();
  });
}

// ---- Streams ----

// Streams 0, 1 and 2 are the standard ones, which are never closed. Each
// file opened is a new number, never one used before. `alone` says no
// other task is live.
export function createStreams(alone) {
  const streams = new Map([0, 1, 2].map(fd => [fd, {fd, last: Promise.resolve()}]));
  let next = 3, input = null;

  function queued(stream, operation) {
    const held = streams.get(stream);
    if (!held) return Promise.reject(badDescriptor());
    const done = held.last.then(() => operation(held.fd));
    held.last = done.catch(() => {});
    return done;
  }

  return {
    async open(path, mode) {
      const flags = mode === 0 ? 'r' : 'w';
      const fd = alone() ? now(openSync, path, flags) : await called(open, path, flags);
      streams.set(next, {fd, last: Promise.resolve()});
      return next++;
    },
    read(stream, maximum) {
      if (stream === 0) {
        input ??= standardInput();
        return queued(stream, () => input(maximum));
      }
      const file = stream > 2 && alone();
      return queued(stream, fd => file ? readSomeNow(fd, maximum) : readSome(fd, maximum));
    },
    write(stream, bytes) {
      const file = stream > 2 && alone();
      return queued(stream, fd => file ? writeAllNow(fd, bytes) : writeAll(fd, bytes));
    },
    readFile: (path, limit) => alone() ? readWholeNow(path, limit) : readWhole(path, limit),
    writeFile: (path, bytes) => alone() ? now(writeFileSync, path, bytes) : called(writeFile, path, bytes),
    close(stream) {
      if (stream < 3) return Promise.reject(badDescriptor());
      const file = alone();
      return queued(stream, fd => { streams.delete(stream); return file ? now(closeSync, fd) : called(close, fd); });
    },
    // The files the program left open close once what they were asked
    // finishes; a read of standard input is left waiting.
    async shutdown() {
      if (input) process.stdin.destroy();
      const files = [...streams].filter(([stream]) => stream > 2);
      await Promise.all(files.map(([, held]) => held.last.then(() => called(close, held.fd)).catch(() => {})));
    },
  };
}
