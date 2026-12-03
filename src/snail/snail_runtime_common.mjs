//
// Shared instantiation and runtime imports
//

/**
 * Instantiate a compiled program, supplying the imports its externs name.
 *
 * A text reaches an import as the address of its span.
 *
 * @param {BufferSource} bytes
 * @param {(text: string) => void} write
 * @returns {Promise<WebAssembly.Instance>}
 */
export async function instantiate(bytes, write) {
    const { instance } = await WebAssembly.instantiate(bytes, {
        snail_runtime: {
            snail_runtime__print_utf8(text) {
                write(readText(instance.exports, text));
            },
        },
    });
    return instance;
}

//
// Text in the program's memory
//
// A text is a span: the address of a boxed array of bytes, an offset into it,
// and a count, each one word. The boxed array is a count word, a length word,
// then the bytes. An address is a number on wasm32 and a BigInt on wasm64.
//

function wordBytes(address) {
    return typeof address === "bigint" ? 8 : 4;
}

function readWord(exports, address, index) {
    const view = new DataView(exports.memory.buffer);
    const at = Number(address) + index * wordBytes(address);
    return typeof address === "bigint"
        ? Number(view.getBigUint64(at, true))
        : view.getUint32(at, true);
}

function readText(exports, span) {
    const box = readWord(exports, span, 0);
    const start = box + 2 * wordBytes(span) + readWord(exports, span, 1);
    const count = readWord(exports, span, 2);
    const bytes = new Uint8Array(exports.memory.buffer, start, count);
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
}
