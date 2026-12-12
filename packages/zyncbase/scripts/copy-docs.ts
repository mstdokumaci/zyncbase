import { cpSync, existsSync, rmSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const pkgDir = path.resolve(scriptDir, "..");
const srcDocs = path.resolve(pkgDir, "../../docs");
const destDocs = path.join(pkgDir, "docs");

if (!existsSync(srcDocs)) {
	throw new Error(`copy-docs: missing docs directory at ${srcDocs}`);
}

rmSync(destDocs, { recursive: true, force: true });
cpSync(srcDocs, destDocs, { recursive: true });
