// Time each exported function: the least of several calls in one instance,
// after one call that is not counted.
import { readFile } from "node:fs/promises";

const cases = JSON.parse(await readFile(process.argv[2], "utf8"));
const runs = Number(process.argv[3] ?? 5);
const imports = { snail_runtime: { snail_runtime__print_utf8() {} } };
for (const { name, wasm, call, args } of cases) {
  const { instance } = await WebAssembly.instantiate(await readFile(wasm), imports);
  const run = instance.exports[call];
  const given = args.map((a) => (typeof a === "string" ? BigInt(a) : a));
  let answer;
  const times = [];
  for (let i = 0; i <= runs; i++) {
    const start = performance.now();
    answer = run(...given);
    times.push(performance.now() - start);
  }
  const least = Math.min(...times.slice(1));
  const live = instance.exports.snail_live_blocks?.();
  const leaked = live ? `   ${live} blocks never freed` : "";
  console.log(`${name.padEnd(28)} ${least.toFixed(2).padStart(10)} ms   = ${answer}${leaked}`);
}
