// The host's side of (snail core io)'s streams, the same in Node and on a
// page. Each operation starts under its ticket through a synchronous
// import that returns at once, and the task that waits on the ticket
// finishes it (tasks.mjs). Until the next finish, the host holds the bytes
// a read read, or the message of a failure, and copies it into the
// runtime's reply when the task asks, at the address the runtime gave. `streams` does the work: Node's files and standard streams
// (host/native/streams.mjs), or a page's console (pageStreams, below).

import {byteSnapshot} from './load.mjs';

const encoder = new TextEncoder(), decoder = new TextDecoder();

// A failure the program is told as an Io-Error carries a code, as Node's
// system errors do. Any other is a fault of the host, which traps the
// task that finishes it.
const isCoded = error => error instanceof Error && typeof error.code === 'string';

export function streamImports(program, tasks, streams) {
  let held = new Uint8Array();
  const memory = () => program().runtime.exports.memory;
  // `operation` answers what the task reads: its number and held bytes.
  const start = (ticket, operation) => tasks().start(Number(ticket), async () => {
    try { return await operation(); }
    catch (error) {
      if (!isCoded(error)) throw error;
      return {answer: -1, bytes: encoder.encode(`${error.code}\0${error.message}`)};
    }
  }, ({answer, bytes = new Uint8Array()}) => { held = bytes; return answer; });

  return {
    'start-open'(ticket, mode, pointer) {
      const path = decoder.decode(byteSnapshot(memory(), pointer));
      start(ticket, async () => ({answer: await streams.open(path, mode)}));
    },
    'start-read'(ticket, stream, maximum) {
      start(ticket, async () => {
        const bytes = await streams.read(stream, maximum);
        return {answer: bytes.length, bytes};
      });
    },
    'start-write'(ticket, stream, pointer) {
      const bytes = byteSnapshot(memory(), pointer);
      start(ticket, async () => { await streams.write(stream, bytes); return {answer: 0}; });
    },
    'start-close'(ticket, stream) {
      start(ticket, async () => { await streams.close(stream); return {answer: 0}; });
    },
    // A limit of -1 is none.
    'start-read-file'(ticket, limit, pointer) {
      const path = decoder.decode(byteSnapshot(memory(), pointer));
      start(ticket, async () => {
        const bytes = await streams.readFile(path, limit);
        return {answer: bytes.length, bytes};
      });
    },
    // The path's UTF-8, a NUL, and the bytes to write.
    'start-write-file'(ticket, pointer) {
      const request = byteSnapshot(memory(), pointer), end = request.indexOf(0);
      const path = decoder.decode(request.subarray(0, end));
      start(ticket, async () => { await streams.writeFile(path, request.subarray(end + 1)); return {answer: 0}; });
    },
    finish: ticket => tasks().finish(Number(ticket)),
    'held-length': () => held.length,
    'held-copy': address => { new Uint8Array(memory().buffer, address, held.length).set(held); },
  };
}

// ---- A page's streams ----

// A page has no files and no standard input. What the program writes to
// standard output and error reaches `print(stream, line)` a line at a
// time, as WASI's writes do (load.mjs's createWasi).
export function pageStreams(print) {
  const lines = new Map();
  const refused = message => Object.assign(new Error(message), {code: 'ENOTSUP'});
  return {
    async open() { throw refused('a page has no files'); },
    async readFile() { throw refused('a page has no files'); },
    async writeFile() { throw refused('a page has no files'); },
    async read() { throw refused('a page has no standard input'); },
    async write(stream, bytes) {
      if (stream !== 1 && stream !== 2) throw Object.assign(new Error('bad file descriptor'), {code: 'EBADF'});
      const {decoder, text} = lines.get(stream) ?? {decoder: new TextDecoder(), text: ''};
      const complete = (text + decoder.decode(bytes, {stream: true})).split('\n');
      lines.set(stream, {decoder, text: complete.pop()});
      for (const line of complete) print(stream, line);
    },
    async close() { throw Object.assign(new Error('bad file descriptor'), {code: 'EBADF'}); },
  };
}
