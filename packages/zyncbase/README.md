<a href="https://github.com/mstdokumaci/zyncbase"><img src="https://raw.githubusercontent.com/mstdokumaci/zyncbase/main/assets/brand/icon-128.png" alt="ZyncBase on GitHub" width="64" height="64"></a>

# zyncbase

Launcher for the [ZyncBase](https://github.com/mstdokumaci/zyncbase) server.

Downloads the native binary matching this package's version on first run, verifies
its checksum, caches it, and executes it with the arguments you pass. There is no
`postinstall` script and no build step.

Install it in the project that runs the server, together with `@zyncbase/client`;
both are released at the same version:

```sh
bun add --exact zyncbase @zyncbase/client
bunx zyncbase --config zyncbase.json
```

To try it without a project:

```sh
bunx zyncbase@latest --help
```

## Environment

| Variable | Purpose |
| --- | --- |
| `ZYNCBASE_BINARY` | Run this binary instead of downloading one (CI, Docker, air-gapped). |
| `ZYNCBASE_CACHE_DIR` | Cache root; defaults to `~/Library/Caches/zyncbase` on macOS and `$XDG_CACHE_HOME/zyncbase` (or `~/.cache/zyncbase`) on Linux. |
| `ZYNCBASE_RELEASE_BASE_URL` | Override the release asset directory, for testing or mirrors. |

Supported: macOS (arm64, x64) and Linux (arm64, x64). The release archives are
unpacked with the system `unzip` (macOS) or `tar` (Linux).

## License

This launcher and the ZyncBase server binary it downloads are licensed under the
[Functional Source License, Version 1.1, ALv2 Future License](https://fsl.software/)
(FSL-1.1-ALv2). See [LICENSE](LICENSE).
