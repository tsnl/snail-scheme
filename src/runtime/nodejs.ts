import { readFile } from "node:fs/promises";
import { stdout } from "node:process";
import { instantiate as instantiateCommon } from "./common";

//
// NodeJS entry point
//

export async function instantiate(url: URL): Promise<WebAssembly.Instance> {
    return instantiateCommon(await readFile(url), text => { stdout.write(text); });
}
