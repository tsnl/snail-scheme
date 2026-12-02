//
// Shared instantiation and runtime imports
//

export async function instantiate(
    bytes: BufferSource,
    write: (text: string) => void,
): Promise<WebAssembly.Instance> {
    const result = await WebAssembly.instantiate(bytes, {
        snail_runtime: {
            snail_runtime__print_utf8(value: WasmBytes): void {
                write(decodeUtf8(value, result.instance.exports as ByteExports));
            },
        },
    });
    return result.instance;
}

//
// UTF-8 access through the compiler's WasmGC bridge
//

function decodeUtf8(value: WasmBytes, exports: ByteExports): string {
    const bytes = Uint8Array.from(
        { length: exports.snail_bytes_length(value) },
        (_, index) => exports.snail_bytes_get(value, index),
    );
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
}

interface ByteExports extends WebAssembly.Exports {
    snail_bytes_length: (value: WasmBytes) => number;
    snail_bytes_get: (value: WasmBytes, index: number) => number;
}

//
// Opaque WasmGC byte-array reference; only Wasm creates or inspects it
//

export type WasmBytes = { readonly [wasmBytesBrand]: true };
declare const wasmBytesBrand: unique symbol;
