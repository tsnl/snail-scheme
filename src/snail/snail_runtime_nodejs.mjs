import { readFile } from "node:fs/promises";
import { stdout } from "node:process";
import { instantiate as instantiateCommon } from "./snail_runtime_common.mjs";

//
// NodeJS entry point
//

/**
 * @param {URL} url
 * @returns {Promise<WebAssembly.Instance>}
 */
export async function instantiate(url) {
    return instantiateCommon(await readFile(url), (text) => {
        stdout.write(text);
    });
}
