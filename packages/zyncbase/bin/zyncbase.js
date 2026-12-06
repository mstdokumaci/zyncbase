#!/bin/sh
':' //; exec "$(command -v bun || command -v node)" "$0" "$@"
// The line above is shell and JS at once: the shell runs Bun when it is on
// PATH, otherwise Node. Bun runs the TypeScript source; Node runs the build,
// since it does not strip types under node_modules. Biome skips this file:
// its formatter would rewrite the line to `":";`, which breaks the shell part.
await import(process.versions.bun ? "../src/cli.ts" : "../dist/cli.js");
