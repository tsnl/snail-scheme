//
// Shared instantiation and runtime imports
//

/**
 * Instantiate a compiled program, supplying the imports its externs name.
 *
 * @param {BufferSource} bytes
 * @param {(text: string) => void} write
 * @returns {Promise<WebAssembly.Instance>}
 */
export async function instantiate(bytes, write) {
    const { instance } = await WebAssembly.instantiate(bytes, {
        snail_runtime: {
            snail_runtime__print_utf8(value) {
                write(decodeUtf8(value, instance.exports));
            },
            snail_runtime__format_int64(value) {
                return encodeUtf8(String(value), instance.exports);
            },
            snail_runtime__format_uint64(value) {
                return encodeUtf8(String(BigInt.asUintN(64, value)), instance.exports);
            },
            snail_runtime__format_float64(value) {
                return encodeUtf8(String(value), instance.exports);
            },
        },
    });
    return instance;
}

//
// UTF-8 access through the compiler's WasmGC bridge
//

// A WasmGC byte array is opaque to JavaScript: only the program's exported
// accessors can read it, or make one.
function decodeUtf8(value, exports) {
    const bytes = Uint8Array.from(
        { length: exports.snail_bytes_length(value) },
        (_, index) => exports.snail_bytes_get(value, index),
    );
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
}

function encodeUtf8(text, exports) {
    const bytes = new TextEncoder().encode(text);
    const value = exports.snail_bytes_new(bytes.length);
    bytes.forEach((byte, index) => exports.snail_bytes_set(value, index, byte));
    return value;
}
