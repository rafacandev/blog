# Improvement plan: make Playwright MCP work out of the box in the OpenCode Podman sandbox

Target: the setup described in [Sandboxing OpenCode with rootless Podman](https://rafacandev.github.io/blog/opencode-podman/).

Status: proposal only. No repo code or `opencode.json` changes are part of this plan. The temporary `opencode.json` workaround used during investigation has been reverted.

## Why this plan exists

The blog already mentions Playwright MCP in its "Notes and limits" section, but in practice an agent could not use it without editing the project's `opencode.json`. Editing that file is not allowed: it is user-owned configuration, not a sandbox fix. The sandbox itself must provide everything the MCP server needs.

Observed failures, in order:

1. `opencode mcp list` → `✗ playwright failed: NotFound: ChildProcess.spawn (npx -y @playwright/mcp@0.0.82 ...)`, i.e. `ENOENT` for `npx`.
2. `tr '\0' '\n' < /proc/1/environ | grep '^PATH='` → `/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin` — no nvm bin. The same was true for the `opencode serve --service` process. Meanwhile an agent's shell *did* have `node`/`npm`/`npx` on `PATH`.
3. After temporarily pointing the MCP command at an absolute `npx`, the server failed with `env: 'node': No such file or directory`: `npx` itself launches its child through `env`, so the child needed a correct `PATH` too.
4. After temporarily adding `PATH` to the MCP server's `environment`, the server connected but Chromium would not launch: `error while loading shared libraries: libglib-2.0.so.0: cannot open shared object file`. `ldd` showed ~20 missing libraries (`libnss3.so`, `libX11.so.6`, `libgbm.so.1`, `libpango-1.0.so.0`, `libasound.so.2`, …).
5. No browser binaries were present in `~/.cache/ms-playwright`; the agent had to download ~300 MB. Extracting into `/tmp` (512 MB tmpfs) filled it to 100% and forced a move to disk.
6. The only way for the agent to keep working was to add an `environment` block to `opencode.json`. That is the defect this plan removes.

Root causes:

- The blog's `BASH_ENV` mechanism guarantees nvm on `PATH` only for processes that go through a non-interactive **bash**. A local MCP server is `spawn("npx", ...)` from the OpenCode Node process with **no shell**, so it inherits whatever `PATH` that long-lived process actually has. In this environment that process did not have nvm on `PATH`. `BASH_ENV` is therefore not a sufficient guarantee.
- Playwright's OS libraries and browser binaries were not installed at image build time. With a read-only rootfs, no root, and no `apt-get` at runtime, an agent cannot fix this properly; it can only build fragile `dpkg-deb -x` shims in the home volume.
- Browser downloads and MCP output land in a 512 MB tmpfs unless the image/wrapper arranges otherwise.
- There is no preflight check that fails early with an actionable message, so the agent discovers each problem one tool call at a time.

Note also: `/work/.nvmrc` pins `v26.5.0`, but only `v22.23.5` was installed. nvm `auto use` cannot satisfy that, which is another reason not to make tool bootstrapping depend on nvm state in the volume.

## Goal / acceptance criteria

With a **fresh** `opencode-home` volume and no edits to `/work/opencode.json`:

- `opencode mcp list` reports `✓ playwright connected`.
- An agent can call the Playwright browser tools, navigate to `http://localhost:4321`, and get a snapshot/screenshot.
- Browser binaries exist at build time; no download happens on first use.
- `ldd <chromium> | grep 'not found'` is empty.
- `/tmp/opencode/playwright-mcp` exists and `/tmp` stays well below its 512 MB limit during normal inspection.
- The result is reproducible from `build.sh` with pinned versions.

## Proposed changes

### P0-1. Put Node on `PATH` independently of `BASH_ENV`

Preferred: install a pinned Node in the image and expose it via `/usr/local/bin`, which is on every process's default `PATH`. Keep nvm for project-specific versions, but never use it as the only source of `npx`.

In `Containerfile`, near the OpenCode install:

```dockerfile
ARG NODE_VERSION=22.23.5
RUN curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" \
      | tar -xJ -C /opt \
    && ln -s "/opt/node-v${NODE_VERSION}-linux-x64/bin/node" /usr/local/bin/node \
    && ln -s "/opt/node-v${NODE_VERSION}-linux-x64/bin/npm" /usr/local/bin/npm \
    && ln -s "/opt/node-v${NODE_VERSION}-linux-x64/bin/npx" /usr/local/bin/npx
ENV PATH=/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin
```

Add a defensive wrapper so even a launcher that execs `opencode` directly (as seen with PID 1) gets a usable environment. Install the real binary as `/usr/local/bin/opencode.bin` and add:

```sh
#!/bin/bash
set -euo pipefail
# shellcheck source=/etc/opencode-sandbox/bash_env
. /etc/opencode-sandbox/bash_env
export PATH
exec /usr/local/bin/opencode.bin "$@"
```

Update `bash_env` so it never leaves the shell without `npx`:

```sh
if ! command -v npx >/dev/null 2>&1 && [ -x /opt/node/bin/npx ]; then
    PATH="/opt/node/bin:$PATH"
fi
export PATH
```

Document why: local MCP servers are spawned directly, not through a shell.

### P0-2. Bake Chromium's system libraries into the image

Do this as `root` during `podman build`, not on first use. In `Containerfile`, after the base tools:

```dockerfile
ARG PLAYWRIGHT_MCP_VERSION=0.0.82
RUN apt-get update \
    && npx -y -p "@playwright/mcp@${PLAYWRIGHT_MCP_VERSION}" \
       playwright install-deps chromium \
    && rm -rf /var/lib/apt/lists/*
```

`install-deps` on trixie installs `libglib2.0-0t64`, `libnss3`, `libnspr4`, `libX11-6`, `libxcb1`, `libgbm1`, `libasound2t64`, `libatk1.0-0t64`, `libpango-1.0-0`, fonts, etc. If relying on the dynamic list proves brittle across distro releases, pin the package list explicitly and keep `install-deps` as the reference.

Add a build-time assertion so a future base-image change cannot silently drop a library:

```dockerfile
# Place this after PLAYWRIGHT_BROWSERS_PATH is set and the browser is installed (P0-3).
RUN if ldd "${PLAYWRIGHT_BROWSERS_PATH}"/chromium-*/chrome-linux64/chrome \
        | grep -q 'not found'; then \
      echo "chromium is missing shared libraries; rebuild with playwright install-deps" >&2; \
      exit 1; \
    fi
```

### P0-3. Bake the pinned browser binaries into the image

`install-browser` in `@playwright/mcp@0.0.82` is an alias for `playwright install` for that exact Playwright build, so it installs the matching revision (in our run: Chromium v1246). Install into an image path readable by uid 1000, not the persistent home:

```dockerfile
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright
RUN npx -y "@playwright/mcp@${PLAYWRIGHT_MCP_VERSION}" install-browser chromium \
    && chown -R 1000:1000 /opt/ms-playwright
```

Replace the blog's "install in the persistent home on first use" advice. Baking it in avoids a ~300 MB first-use download, keeps the home volume small, and makes the sandbox usable without network access at runtime.

### P1-1. Create the MCP output directory at runtime and protect tmpfs

`/tmp` is a runtime tmpfs, so the image cannot create the directory. Add to `opencode-sandbox` (before `exec podman run` there is no container shell, so put it in the container entrypoint/wrapper):

```sh
mkdir -p /tmp/opencode/playwright-mcp
```

Keep `--output-dir /tmp/opencode/playwright-mcp` in the project's MCP config, and note in the blog that with browsers baked into `/opt`, only snapshots/console logs land in tmpfs. If tmpfs pressure remains a problem, offer the alternative of a disk-backed `$HOME/.local/share/opencode/playwright-mcp` output dir.

### P1-2. Add a preflight check and a build smoke test

Add `/usr/local/bin/opencode-sandbox-preflight` (run from the entrypoint, non-fatal warnings for optional servers but fatal for Playwright prerequisites):

- `command -v node && node --version`
- `command -v npx`
- browser binary exists under `$PLAYWRIGHT_BROWSERS_PATH`
- `ldd <chrome> | grep 'not found'` → fail with "rebuild the image; playwright system libs are missing"
- output dir exists and is writable by uid 1000
- optional: `opencode mcp list` reports `✓ playwright connected` (cheap after browsers are baked in)

In `build.sh` (or a `verify.sh` it calls), run a one-shot container that executes the preflight and `opencode mcp list`, so the image is validated before anyone uses it.

### P1-3. Document troubleshooting as an error → fix table

| Symptom | Cause | Fix in image |
| --- | --- | --- |
| `NotFound: ChildProcess.spawn (npx ...)` | MCP server spawned without a shell; nvm not on inherited `PATH` | System Node + `opencode` wrapper (P0-1) |
| `env: 'node': No such file or directory` from `npx` | Child of `npx` also needs `PATH` | Same; never fix by editing MCP `environment` |
| `libglib-2.0.so.0: cannot open shared object file` | Missing OS libs at build | `playwright install-deps chromium` (P0-2) |
| Browser binaries absent | First-use install never ran / no network | Bake `install-browser chromium` (P0-3) |
| `File access denied: outside allowed roots` for screenshots | Bare filename resolves to workspace root | Create output dir; use explicit `/tmp/opencode/playwright-mcp/...` paths |
| tmpfs at 100% | Browser download/extraction into `/tmp` | Browsers in `/opt`, output dir only in `/tmp` |
| `aws-mcp-proxy ... ChildProcess.spawn (docker ...)` | Unrelated CLI absent | Document required CLIs; do not conflate with Playwright |

### P2. Blog text updates

- Correct the claim that `BASH_ENV` alone guarantees MCP spawn: it covers the **shell** tool and shells, not direct `spawn()` from OpenCode's Node process. Show how to verify the *service* process too, not just PID 1:
  `tr '\0' '\n' < /proc/<opencode-service-pid>/environ | grep '^PATH='`.
- Add a dedicated "Playwright works by default" section with the `Containerfile` snippets above, `PLAYWRIGHT_MCP_VERSION` / `NODE_VERSION` / browser revision pins, and the verified `opencode mcp list` output.
- Add an explicit policy note: project `opencode.json` is user-owned and agents must not edit it to work around sandbox gaps; if an agent needs such an edit, treat it as an image defect.
- Add a verification section (commands + expected output) and the troubleshooting table.
- Update the Versions section with Node version, MCP version, Chromium revision, and the fact that deps are baked at build.
- Keep the existing security notes (rootless ≠ VM, key exposure, volume poisoning, read-only rootfs) and the note that runtime system packages are unavailable.

## Suggested order of work

1. P0-1 — Node on `PATH` for all processes (unblocks MCP spawn).
2. P0-2 / P0-3 — system libs and pinned browser baked at build (unblocks browser launch).
3. P1-1 / P1-2 — output dir, tmpfs hygiene, preflight + build smoke test (makes failures obvious).
4. P2 — rewrite the blog sections; add the troubleshooting table and verification steps.

## Trade-offs and out of scope

- Image size grows by roughly 400–700 MB (browser + libs + Node) and build time increases; in exchange, first use needs no download and no root at runtime.
- With a read-only rootfs, updating Node/MCP/Chromium requires an image rebuild; the pinned versions must be bumped deliberately.
- Container containment, key exposure, and `$PWD` mount risks are unchanged.
- Other MCP servers with missing CLI dependencies (for example `aws-mcp-proxy` requiring `docker`) are a separate issue; the preflight table can list them but fixing them is not part of this plan.
- Temporary artifacts from the investigation (`~/.cache/playwright-deps`, downloaded browser cache in the home volume, extracted libs) are not part of the solution and should be discarded when the image is rebuilt.
