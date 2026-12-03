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
            snail_runtime__write_int64(value) {
                write(String(value));
            },
            snail_runtime__write_uint64(value) {
                write(String(BigInt.asUintN(64, value)));
            },
            snail_runtime__write_float64(value) {
                write(String(value));
            },
        },
    });
    return instance;
}

//
// UTF-8 access through the compiler's WasmGC bridge
//

// A WasmGC byte array is opaque to JavaScript: only the program's exported
// accessors can read it.
function decodeUtf8(value, exports) {
    const bytes = Uint8Array.from(
        { length: exports.snail_bytes_length(value) },
        (_, index) => exports.snail_bytes_get(value, index),
    );
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
}
