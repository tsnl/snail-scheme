import { instantiate as instantiateCommon } from "./common";

//
// Browser entry point
//

export async function instantiate(url: URL): Promise<WebAssembly.Instance> {
    const response = await fetch(url);
    if (!response.ok) {
        throw new Error(`Cannot load Wasm: ${response.status} ${response.statusText}`);
    }
    return instantiateCommon(await response.arrayBuffer(), write);
}

//
// Browser output
//

function write(text: string): void {
    const output = document.getElementById("output");
    if (output) output.append(document.createTextNode(text));
    else console.log(text);
}
