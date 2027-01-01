# ZyncBase Project Overview

High-performance, multi-threaded real-time database built with Zig.

Important: Project is still in early development stage. Give no consideration to legacy support or backward compatibility, assume green field. Implement everything as a clean cut-off!

## Tech Stack
- **Core:** Zig 0.17.1
- **Database:** SQLite (integrated with WAL mode)
- **Networking:** uWebSockets, LibreSSL (statically linked on supported platforms; system OpenSSL on FreeBSD and other Unix targets)
- **Serialization:** MessagePack (`zig-msgpack`)

## Codebase Structure
- `src/`: Core Zig source code.
    - `main.zig`: Entry point.
    - `server.zig`: WebSocket server implementation.
    - `storage_engine.zig`: SQLite persistence layer.
    - `message_handler.zig`: Protocol and message processing logic.
    - `uwebsockets_wrapper.zig`: Integration with the uWebSockets C library.
- `tests/`: End-to-end and integration tests.
- `docs/`: Developer-facing documentation, guides, operations runbooks, and public API/config references (`docs.zyncbase.dev` source of truth).
- `specs/`: Maintainer-only architectural decisions (`architecture/`) and internal engine/SDK implementation specs (`implementation/`).
- `vendor/`: Third-party dependencies (uWebSockets, µSockets).
- `scripts/`: Build, patch, and utility scripts.
- `patches/`: Custom patches applied to vendor code.
- `packages/zyncbase/`: Server launcher CLI (`zyncbase`, `zyncbase dev`) and `zyncbase/dev` runtime.
- `sdk/typescript/`: TypeScript SDK packages (`client`, `backend`, `testing`).

# Code Style and Conventions

## Documentation & Specs Source of Truth
- `docs/` is the single source of truth for developer-facing documentation, operations runbooks, and public API/configuration contracts (kept self-contained with relative `.md` links and YAML frontmatter).
- `specs/` is maintainer-only (`architecture/` and `implementation/`); `specs/implementation/` links into `docs/reference/` and `docs/operations/` for public contracts instead of duplicating them.
- Run `bun run specs:check` to validate links, heading anchors, frontmatter, `docs/nav.json`, and boundary rules across both `specs/` and `docs/`.
- Markdown code blocks use 2-space indentation, never tabs (GitHub renders a tab as 8 columns); `bun run specs:check` enforces this.

## Zig Coding Style
- Follow standard Zig conventions: PascalCase for types, type aliases, and functions returning types; camelCase for other functions; snake_case for variables, constants, and parameters.
- Use `std.Build` for project configuration.
- Heavy use of error unions and explicit memory management (standard Zig patterns).
- **ArrayList Initialization (since Zig 0.16):** Prefer initializing with `.empty` (e.g., `var list = std.ArrayList(T).empty;`). The `Allocator` must be provided to methods like `append(allocator, item)` and `deinit(allocator)`.
- **`std.Io` casing:** Always use PascalCase `std.Io` (not lowercase `std.io`). Example: `var reader: std.Io.Reader = .fixed(bytes);`
- Never add code to production just to accomodate tests. For that we have test helpers.

## Bug Fixing
- We do not fix theoretical bugs or cover for future potential bugs.
- If a bug is user-reachable, we should first write a failing red test and reproduce it before fixing. If the test requires extensive mocking and faking, it is probably tested in the wrong place, or it is a bug not worth fixing.
- If an improvement will reduce the complexity of the design or the code, we can accept it, but the code should really get simplified and lose lines.

## Linting and Formatting
- **Linter:** Use `bun run lint` to maintain code quality and catch common pitfalls. `zsort` (import sorting), `zlint`, `zwanzig` (static analysis), plus `zig fmt`.
- **Fixing imports:** Run `bun run lint:fix` to auto-sort imports (`zsort fix`) and reformat (`zig fmt`).

# Suggested Commands for ZyncBase

## Building
- **Debug Build:** `zig build`
- **Release Build:** `zig build -Doptimize=ReleaseFast`
- **Build TypeScript SDKs:** `bun run build:sdk` (the `zyncbase` launcher and every `@zyncbase/*` package, in dependency order)
- **Build Launcher:** `bun run --filter zyncbase build` (the Node build and `zyncbase/dev` types; Bun runs `packages/zyncbase/src` directly)

## Testing
- **Run All Tests:** `zig build test -Doptimize=Debug --summary all`
- **Filter Tests:** `zig build test -Doptimize=Debug -Dtest-filter="test_name" --summary all`
- **E2E Tests:** `bun run test:e2e` (Run after every set of zig code changes to ensure that the server-client communication is not broken)
- **Thread Safety:** `bun run test:tsan` (Run after every set of zig code changes to ensure thread safety is still ensured)
- **Safe Mode:** `bun run test:safe` (Run after every set of zig code changes to ensure memory safety is still ensured)
- **SDK Tests:** `bun test sdk`
- **Launcher Tests:** `bun test packages/zyncbase`

## Linting
- **Run Linter:** `bun run lint`
- **Fix Imports & Format:** `bun run lint:fix`
- **Biome Check:** `bunx biome check --write --error-on-warnings`

# Actions Upon Task Completion

Before submitting a task or notifying the user, run these checks:

1. **Run Linter:**
   - Run `bun run lint` to ensure no new linting issues were introduced. Fix or suppress as necessary.
   - **Biome Check:** Run `bunx biome check --write --error-on-warnings` to format and lint TypeScript/JavaScript code.
   - **Specs & Docs Check:** If `docs/` or `specs/` was touched, run `bun run specs:check`.

2. **Run relevant tests:**
   - If core logic was changed, run `zig build test`.
   - If specific modules were touched, run the corresponding unit test (e.g., `zig build test -Doptimize=Debug -Dtest-filter="module_name"`).
   - **Important:** If SDK code was changed, rebuild them first with `bun run build:sdk` before running E2E tests.
   - If protocol-level changes were made, run `bun run test:e2e`.
   - **SDK Tests:** If SDK code was changed, run `bun test sdk`.

3. **Check for Sanitizer Regressions:**
   - Occasionally run `bun run test:safe` to ensure no new race conditions were introduced.

4. **Check for Client-Server Communication:**
   - Occasionally run `bun run test:e2e` to ensure the server-client communication is not broken.
