//
// Shared instantiation and runtime imports
//

/**
 * Instantiate a compiled program, supplying the imports its externs name.
 *
 * A text reaches an import as the address of its span, and an import that
 * answers a text is given the address to write the span at.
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
            snail_runtime__format_int64(value, out) {
                writeText(instance.exports, out, String(value));
            },
            snail_runtime__format_uint64(value, out) {
                writeText(instance.exports, out, String(BigInt.asUintN(64, value)));
            },
            snail_runtime__format_float32(value, out) {
                writeText(instance.exports, out, formatFloat32(value));
            },
            snail_runtime__format_float64(value, out) {
                writeText(instance.exports, out, String(value));
            },
        },
    });
    return instance;
}

// JavaScript numbers are Float64s, so String() would spell a Float32 widened:
// 0.1 as 0.10000000149011612. Instead, take the fewest significant digits that
// round back to the same Float32, at most 9, and spell that number.
function formatFloat32(value) {
    if (!Number.isFinite(value)) {
        return String(value);
    }
    for (let digits = 1; digits < 9; digits += 1) {
        const shorter = Number(value.toPrecision(digits));
        if (Math.fround(shorter) === value) {
            return String(shorter);
        }
    }
    return String(Number(value.toPrecision(9)));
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

function writeWord(exports, address, index, value) {
    const view = new DataView(exports.memory.buffer);
    const at = Number(address) + index * wordBytes(address);
    if (typeof address === "bigint") {
        view.setBigUint64(at, BigInt(value), true);
    } else {
        view.setUint32(at, value, true);
    }
}

function readText(exports, span) {
    const box = readWord(exports, span, 0);
    const start = box + 2 * wordBytes(span) + readWord(exports, span, 1);
    const count = readWord(exports, span, 2);
    const bytes = new Uint8Array(exports.memory.buffer, start, count);
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
}

function writeText(exports, out, text) {
    const bytes = new TextEncoder().encode(text);
    const wide = typeof out === "bigint";
    const box = exports.snail_alloc_bytes(wide ? BigInt(bytes.length) : bytes.length);
    // Allocating may have grown the memory, which replaces its buffer.
    const start = Number(box) + 2 * wordBytes(out);
    new Uint8Array(exports.memory.buffer, start, bytes.length).set(bytes);
    writeWord(exports, out, 0, Number(box));
    writeWord(exports, out, 1, 0);
    writeWord(exports, out, 2, bytes.length);
}
