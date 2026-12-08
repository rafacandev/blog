---
title: Sandboxing OpenCode with rootless Podman
description: Recipe for a disposable rootless Podman sandbox on Debian, with a pinned system Node, nvm, a persistent home volume, baked-in Playwright, and only the project mounted.
order: 100
---

# Sandboxing OpenCode with rootless Podman

One-shot rootless Podman sandbox for [OpenCode](https://opencode.ai): Debian trixie (glibc), a pinned system Node, `nvm`, a persistent `opencode-home` volume, Playwright MCP prerequisites baked into the image, and only `$PWD` mounted at `/work`.

**This is container containment, not a VM.** The provider key lives inside the sandbox and is readable there.

## Prerequisites

```bash
sudo apt install podman uidmap slirp4netns fuse-overlayfs dbus-user-session
podman info --format '{{.Host.Security.Rootless}}'   # expect true
```

`--userns keep-id:uid=1000,gid=1000` needs Podman 4.x.

## Files

Download these into one directory; that directory is the build context.

- [Containerfile](./Containerfile)
- [bash_env](./bash_env)
- [entrypoint](./entrypoint)
- [preflight](./preflight)
- [build.sh](./build.sh)
- [opencode-sandbox](./opencode-sandbox)

```text
opencode-podman/
├── Containerfile
├── bash_env
├── entrypoint
├── preflight
├── build.sh
└── opencode-sandbox
```

## Build

```bash
./build.sh
# or
podman build --format docker -f Containerfile -t opencode-sandbox:local .
```

`--format docker` keeps the `SHELL` instruction (and `pipefail`); Podman's default OCI format ignores it.

`build.sh` finishes with a smoke test: a one-shot container with a throwaway tmpfs home (no `opencode-home` volume, so nothing is polluted) that runs the preflight and `opencode mcp list` against a temp global config. The image is validated before anyone uses it, and no project's `opencode.json` is touched.

## Run

```bash
./opencode-sandbox                  # current directory
./opencode-sandbox ~/project        # specific project
./opencode-sandbox ~/project -- --model provider/model
```

Optional PATH link:

```bash
ln -s "$PWD/opencode-sandbox" ~/.local/bin/opencode-sandbox
```

What the wrapper sets up:

- `--userns keep-id:uid=1000,gid=1000`: host user maps to 1000 inside; written files map back to the host user.
- `opencode-home` volume at `/home/sandbox`.
- project directory at `/work` (read-write).
- `--read-only` rootfs; tmpfs `/tmp`, `/run`, `/var/tmp`; `--cap-drop=ALL`; `no-new-privileges`; pids/memory limits.

What's baked into the image:

- **System Node** (`/opt/node`, symlinked into `/usr/local/bin`): `node`, `npm`, and `npx` are on the default PATH of every process, independent of nvm.
- **nvm** itself (`/opt/nvm`); Node versions land in the persistent home volume.
- **Chromium's system libraries** (`playwright install-deps`) and **Chrome for Testing** (`install-browser chrome`) under `/opt/ms-playwright`: Playwright MCP prerequisites need no download and no root at runtime.
- **`$HOME/SANDBOX.md`**: a copy of this page, refreshed on every start. Agents inside the container can read how their container was built — useful for troubleshooting; the source of truth lives in the image at `/etc/opencode-sandbox/README.md`.

### Node on PATH for every process

The image pins a system Node in `/usr/local/bin`, so `node`, `npm`, and `npx` are on the default PATH of every process. nvm is layered on top for project-specific versions, but nothing depends on its state:

- Node versions live in the persistent home volume (`$NVM_DIR`). A fresh volume starts with **no** nvm-managed Node at all.
- Sourcing `nvm.sh` runs `nvm_auto use`, which activates a version only if a `default` alias exists or `.nvmrc` resolves to an **installed** version. It fails silently otherwise (`--silent`) and leaves PATH untouched — for PID 1 and for every shell. `BASH_ENV` was never the failure point: it always runs; nvm just has nothing to activate.

Tools reach Node in two ways:

| Path | Launch | Node from |
|------|--------|-----------|
| Shell tool | `bash -c` | system Node; nvm may override via `BASH_ENV` |
| Local MCP server | `spawn("npx", ...)` from OpenCode's Node process | inherited PATH (system Node) |

A local MCP server gets no shell of its own, so it depends entirely on the PATH it inherits. `BASH_ENV` covers processes launched through bash — the entrypoint and the shell tool — but never a direct spawn; the system Node is what makes MCP spawns work regardless.

Check the running container:

```bash
opencode mcp list                               # ✓ for each configured server
tr '\0' '\n' < /proc/1/environ | grep '^PATH='  # includes /usr/local/bin, plus the nvm bin dir if nvm activated anything
```

### Playwright MCP works by default

- Chromium's system libraries and the browser are baked at build time, nothing runs as root at runtime, and a build-time `ldd` assertion fails the image build if a base-image change drops a shared library.
- On Debian, `playwright install-deps chromium` (the pinned `@playwright/mcp` version's own tooling) installs `google-chrome-stable` (the official .deb) with all required libraries. `install-browser chrome` then resolves the `chrome` channel — what `@playwright/mcp` launches by default (`--browser` accepts `chrome`/`firefox`/`webkit`/`msedge`) — to that system browser, and downloads only the matching ffmpeg build into `/opt/ms-playwright`. The browser revision is therefore the Google Chrome stable .deb current at build time, not a separately pinned build.
- If your config pins a different browser, bake the matching one and adjust the assertion.
- The entrypoint pre-creates `/tmp/opencode/playwright-mcp`. Point `--output-dir` there; with browsers in `/opt`, only snapshots/console logs land in the 512 MB `/tmp` tmpfs. If tmpfs pressure matters, point at a disk-backed `$HOME/.local/share/opencode/playwright-mcp` instead.
- The MCP server package itself is fetched by `npx` on first use and cached in the home volume (network is open by design).
- Persistent profiles live in the home volume (`~/.cache/ms-playwright/mcp-{channel}-{workspace-hash}`); a profile can only be used by one browser at a time, so parallel clients need `--isolated` or distinct `--user-data-dir`s.
- Add the server in **your own** config (project `opencode.json` or global `~/.config/opencode/opencode.json`); the sandbox never edits it. OpenCode v2 reads servers under `mcp.servers` and uses `disabled` (not `enabled`) to keep one configured without connecting it. Policy: if an agent needs to edit that file to work around a sandbox gap, treat it as an image defect.

```json
{
  "$schema": "opencode.ai/config.json",
  "mcp": {
    "servers": {
      "playwright": {
        "type": "local",
        "command": [
          "npx",
          "-y",
          "@playwright/mcp@0.0.82",
          "--headless",
          "--output-dir",
          "/tmp/opencode/playwright-mcp"
        ]
      }
    }
  }
}
```

`--headless` because the container has no display.

#### Verification

```bash
./build.sh   # build + smoke test (preflight, then opencode mcp list)
```

Inside the sandbox:

```bash
opencode mcp list                  # ✓ playwright connected
ldd "$(command -v google-chrome >/dev/null && echo /opt/google/chrome/chrome || find /opt/ms-playwright -name chrome -path '*chrome-linux*' | head -n 1)" \
  | grep 'not found'               # empty output
ls /tmp/opencode/playwright-mcp    # exists, writable
```

#### Troubleshooting

| Symptom | Cause | Fix in image |
| --- | --- | --- |
| `NotFound: ChildProcess.spawn (npx ...)` | MCP server spawned without a shell; PATH had no `npx` | System Node in `/usr/local/bin` (baked); never fix by editing MCP `environment` |
| `env: 'node': No such file or directory` from `npx` | Child of `npx` also needs `node` on PATH | Same — `npx` is a `#!/usr/bin/env node` script |
| `libglib-2.0.so.0: cannot open shared object file` | Chromium system libs missing | `playwright install-deps chromium` at build; the `ldd` assertion fails the build instead |
| Browser binaries absent, ~300 MB download on first use | Install never ran at build | `install-deps` + `install-browser chrome` at build (system Google Chrome + ffmpeg in `/opt/ms-playwright`) |
| `File access denied: outside allowed roots` for screenshots | Bare filename resolves to the workspace root | Use explicit `/tmp/opencode/playwright-mcp/...` paths |
| `/tmp` at 100% | Browser download/extraction into the tmpfs | Browsers live in `/opt`; the output dir in `/tmp` holds only snapshots/logs |
| `No MCP servers configured` right after starting OpenCode | Known cold-start race: the background service boots a new location asynchronously | Rerun `opencode mcp list` after a few seconds |
| Servers configured but never listed by `opencode mcp list` | v1 config shape (`mcp.<name>`) | Use the v2 shape: `mcp.servers.<name>` (see config above) |
| `aws-mcp-proxy ... ChildProcess.spawn (docker ...)` | Unrelated CLI absent from the image | Add required CLIs via image rebuild; not a Playwright issue |

## Reset

```bash
podman volume inspect opencode-home
opencode auth logout <provider>
podman volume rm opencode-home    # auth, config, DB, history, nvm-managed Node, MCP cache
```

## Notes and limits

- Not a VM: shares the host kernel. Rootless reduces risk, doesn't remove it.
- Key exfiltration: the agent can read its own credentials and the network is open. Use a dedicated low-limit key.
- Volume poisoning: `/home/sandbox` is writable and persists (config, plugins, MCP, auth, `SANDBOX.md` — the entrypoint refreshes `SANDBOX.md` each start, everything else does not reset itself). Inspect and reset when in doubt.
- No runtime system packages: no `apt-get`, `sudo`, or `/etc` writes. Rebuild the image to add tools.
- Network is unrestricted by design.
- `$PWD` is read-write: `.env`, `.npmrc`, `.git` credentials are exposed. Keep secrets out.
- `nvm` is not a system package manager; sourcing `nvm.sh` activates nothing when nothing is installed and `.nvmrc` is unsatisfiable.
- `BASH_ENV` is a bash feature: anything launched without a shell relies on the PATH it inherits. The entrypoint and the shell tool go through bash; MCP spawns do not, which is why the system Node exists.
- Playwright MCP: prerequisites are baked at build time (see [Playwright MCP works by default](#playwright-mcp-works-by-default)); the rootfs is read-only and there is no root at runtime, so nothing can be installed on first use.
- `--read-only` protects the image, not `opencode-home` or `/work`.

Stronger boundaries if needed: gVisor, Kata/Firecracker, or a microVM sandbox.

## Versions

Podman 4.9.3 rootless · Debian 13 trixie · OpenCode 2.4.4 · Node 22.23.5 (system, in `/usr/local/bin`) · nvm v0.41.0 (versions in the home volume) · `@playwright/mcp` 0.0.82 (Playwright 1.64.0-alpha; Google Chrome stable .deb current at build time via its `install-deps`) · Playwright prerequisites baked at build · user 1000:1000 · image `opencode-sandbox:local`.

## Appendix: file contents

### [Containerfile](./Containerfile)

```dockerfile
# Containerfile for a one-shot rootless Podman sandbox.
# Debian trixie (glibc) instead of Alpine (musl).
FROM debian:trixie-slim

ARG OPENCODE_VERSION=2.4.4
ARG OPENCODE_ASSET=opencode-linux-x64.tar.gz
ARG NVM_VERSION=v0.41.0
ARG NODE_VERSION=22.23.5
ARG PLAYWRIGHT_MCP_VERSION=0.0.82
ARG DEBIAN_FRONTEND=noninteractive

USER root

# Base tools, a C toolchain for nvm/native npm modules, and some extras.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bash \
        ca-certificates \
        curl \
        wget \
        git \
        coreutils \
        tar \
        gzip \
        xz-utils \
        unzip \
        zip \
        grep \
        sed \
        util-linux \
        findutils \
        binutils \
        build-essential \
        python3 \
        libssl-dev \
        pkg-config \
        less \
        procps \
        psmisc \
        jq \
        ripgrep \
        fd-find \
        file \
        tree \
        vim-tiny \
        passwd \
    && rm -rf /var/lib/apt/lists/*

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Debian's fd-find installs the binary as fdfind.
RUN if [ -x /usr/bin/fdfind ]; then ln -sf /usr/bin/fdfind /usr/local/bin/fd; fi

RUN groupadd -g 1000 sandbox \
    && useradd -m -u 1000 -g 1000 -s /bin/bash sandbox \
    && mkdir -p /work /opt/nvm /opt/node /etc/opencode-sandbox \
    && chown -R 1000:1000 /work /home/sandbox

# Pin OpenCode and use the glibc build, not the musl one.
# Override OPENCODE_ASSET for arm64 (opencode-linux-arm64.tar.gz)
# or pre-AVX2 CPUs (opencode-linux-x64-baseline.tar.gz).
RUN curl -fsSL "https://opencode.ai/files/bin/${OPENCODE_VERSION}/${OPENCODE_ASSET}" \
      | tar -xz -C /usr/local/bin \
    && chmod 0755 /usr/local/bin/opencode

# Pinned system Node, independent of nvm. Local MCP servers are spawned
# directly by OpenCode's Node process with no shell, so they inherit this
# PATH as-is; nvm cannot be relied on for that (see bash_env).
# The architecture is picked from the base image; note nodejs.org names
# amd64 builds "x64", not what dpkg reports.
RUN node_arch="$(dpkg --print-architecture)" \
    && case "$node_arch" in amd64) node_arch=x64 ;; esac \
    && curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${node_arch}.tar.xz" \
      | tar -xJ -C /opt/node --strip-components=1 \
    && ln -s /opt/node/bin/node /usr/local/bin/node \
    && ln -s /opt/node/bin/npm /usr/local/bin/npm \
    && ln -s /opt/node/bin/npx /usr/local/bin/npx

# nvm itself lives in the image; Node versions go into the persistent home volume.
RUN curl -fsSL "https://raw.githubusercontent.com/nvm-sh/nvm/${NVM_VERSION}/install.sh" \
      | NVM_DIR=/opt/nvm PROFILE=/dev/null bash \
    && chmod -R a+rX /opt/nvm \
    && /bin/bash -c 'NVM_DIR=/opt/nvm; . /opt/nvm/nvm.sh; nvm --version'

COPY bash_env /etc/opencode-sandbox/bash_env
COPY entrypoint /usr/local/bin/opencode-sandbox-entrypoint
COPY preflight /usr/local/bin/opencode-sandbox-preflight
COPY README.md /etc/opencode-sandbox/README.md

ENV HOME=/home/sandbox \
    XDG_CONFIG_HOME=/home/sandbox/.config \
    XDG_DATA_HOME=/home/sandbox/.local/share \
    XDG_STATE_HOME=/home/sandbox/.local/state \
    XDG_CACHE_HOME=/home/sandbox/.cache \
    NVM_DIR=/home/sandbox/.nvm \
    NVM_SOURCE=/opt/nvm \
    PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright \
    SHELL=/bin/bash \
    BASH_ENV=/etc/opencode-sandbox/bash_env \
    NPM_CONFIG_UPDATE_NOTIFIER=false

# Playwright MCP prerequisites are baked at build time: the rootfs is
# read-only at runtime, there is no root, and a first-use browser download
# would land in the 512 MB /tmp tmpfs. On Debian, "playwright
# install-deps chromium" installs google-chrome-stable (the .deb) with all
# required libraries; "install-browser chrome" then resolves the chrome
# channel to that system browser (it downloads only the matching ffmpeg
# build into /opt/ms-playwright). This is the pinned @playwright/mcp
# version's own tooling, so the browser revision follows the Google
# Chrome stable .deb current at build time.
RUN apt-get update \
    && env HOME=/root npx -y -p "@playwright/mcp@${PLAYWRIGHT_MCP_VERSION}" \
        playwright install-deps chromium \
    && rm -rf /var/lib/apt/lists/* /root/.npm \
    && env HOME=/root npx -y "@playwright/mcp@${PLAYWRIGHT_MCP_VERSION}" install-browser chrome \
    && rm -rf /root/.npm /root/.cache \
    && chown -R 1000:1000 /opt/ms-playwright

# Build-time assertion: a base-image change must not silently drop a
# shared library. The build fails here instead of the first browser
# launch. Note /usr/bin/google-chrome is a shell wrapper; ldd needs the
# real ELF binary. Falls back to a Chrome for Testing build if a future
# Playwright stops resolving the channel to a system browser.
RUN if [ -x /opt/google/chrome/chrome ]; then \
        chrome_bin=/opt/google/chrome/chrome; \
    else \
        chrome_bin="$(find /opt/ms-playwright -type f -name chrome -path '*chrome-linux*' | head -n 1)"; \
    fi \
    && if [ -z "$chrome_bin" ]; then \
        echo "error: no chrome binary in the image; install-browser failed" >&2; \
        exit 1; \
    fi \
    && if ldd "$chrome_bin" | grep -q 'not found'; then \
        echo "error: chrome is missing shared libraries; rebuild with 'playwright install-deps'" >&2; \
        exit 1; \
    fi \
    && echo "build: chromium-based browser at ${chrome_bin}: shared libraries resolve"

RUN mkdir -p /home/sandbox/.nvm \
    && chown -R 1000:1000 /home/sandbox \
    && chmod 0755 /usr/local/bin/opencode-sandbox-entrypoint /usr/local/bin/opencode-sandbox-preflight \
    && chmod 0644 /etc/opencode-sandbox/bash_env /etc/opencode-sandbox/README.md

USER 1000:1000
WORKDIR /work

# The entrypoint is a non-interactive bash, so BASH_ENV is sourced before
# OpenCode starts: node/npm/npx are on PATH and inherited by every process
# it spawns. It also pre-creates the MCP output dir in the /tmp tmpfs,
# refreshes $HOME/SANDBOX.md from the recipe baked into the image, and
# runs the warnings-only preflight.
ENTRYPOINT ["/usr/local/bin/opencode-sandbox-entrypoint"]
```

### [bash_env](./bash_env)

```bash
# shellcheck shell=sh
# Sourced by noninteractive bash via BASH_ENV.

export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
export NVM_SOURCE="${NVM_SOURCE:-/opt/nvm}"

# Defensive floor: the image pins a system Node under /usr/local/bin, but
# if some launcher stripped PATH, fall back to the install dir so
# node/npm/npx are never missing. Local MCP servers are spawned by
# OpenCode directly (no shell) and inherit this PATH as-is.
if ! command -v npx >/dev/null 2>&1 && [ -x /opt/node/bin/npx ]; then
    PATH="/opt/node/bin:$PATH"
    export PATH
fi

# nvm is preinstalled in the image at /opt/nvm; Node versions land in the
# persistent home volume. Sourcing nvm.sh runs "nvm_auto use": it activates
# a version only when a default alias exists or .nvmrc resolves to an
# installed version. It fails silently otherwise and leaves PATH untouched,
# with the system Node still in place. nvm is a per-project layer, never
# the thing the sandbox's tooling depends on.
if [ -s /opt/nvm/nvm.sh ]; then
    . /opt/nvm/nvm.sh
fi

# If an agent installed its own nvm copy in the persistent home, source
# that too. (Code from the writable volume runs inside the sandbox as the
# agent; it gains no privilege by being sourced here.)
if [ -s "$NVM_DIR/nvm.sh" ]; then
    . "$NVM_DIR/nvm.sh"
fi
```

### [entrypoint](./entrypoint)

```bash
#!/bin/bash
# Container entrypoint. A non-interactive bash sources BASH_ENV
# (/etc/opencode-sandbox/bash_env), so node/npm/npx are on PATH before
# OpenCode starts, and every process it spawns inherits that PATH.
set -euo pipefail

# /tmp is a runtime tmpfs, so the image cannot pre-create the MCP
# output directory.
mkdir -p /tmp/opencode/playwright-mcp

# Give agents inside the container a copy of the sandbox recipe so they
# can understand how their container was built (troubleshooting aid).
# The source of truth is baked into the image at
# /etc/opencode-sandbox/README.md; refreshed on every start so an image
# rebuild updates the copy.
cp /etc/opencode-sandbox/README.md "$HOME/SANDBOX.md"

# Warnings only; the hard guarantees (shared libraries, browser binaries)
# are asserted at image build time. Disable with
# OPENCODE_SANDBOX_PREFLIGHT=0.
if [ "${OPENCODE_SANDBOX_PREFLIGHT:-1}" != "0" ]; then
    opencode-sandbox-preflight || true
fi

exec opencode "$@"
```

### [preflight](./preflight)

```bash
#!/usr/bin/env bash
# Runtime sanity checks for the sandbox. Warnings only: the hard
# guarantees (shared libraries, browser binaries) are asserted at image
# build time. The entrypoint runs this on every start; disable with
# OPENCODE_SANDBOX_PREFLIGHT=0.
set -u

ok()   { echo "preflight: ok: $*"; }
warn() { echo "preflight: warning: $*" >&2; }

if [ "$(id -u)" = "1000" ]; then
    ok "running as uid 1000"
else
    warn "not running as uid 1000; file ownership will not map back to the host user"
fi

if command -v node >/dev/null 2>&1; then
    ok "node $(node --version 2>/dev/null || echo '?') on PATH"
else
    warn "node is not on PATH; local MCP servers are spawned by OpenCode directly (no shell) and fail with ENOENT"
fi

if command -v npx >/dev/null 2>&1; then
    ok "npx on PATH"
else
    warn "npx is not on PATH; MCP servers configured with npx will fail to spawn"
fi

chrome_bin=""
if [ -x /opt/google/chrome/chrome ]; then
    chrome_bin=/opt/google/chrome/chrome
else
    chrome_bin="$(find "${PLAYWRIGHT_BROWSERS_PATH:-/opt/ms-playwright}" -type f -name chrome -path '*chrome-linux*' 2>/dev/null | head -n 1)"
fi
if [ -n "$chrome_bin" ]; then
    ok "chrome at ${chrome_bin}"
    if ldd "$chrome_bin" 2>/dev/null | grep -q 'not found'; then
        warn "chrome is missing shared libraries; rebuild the image (playwright install-deps)"
    else
        ok "chrome shared libraries resolve"
    fi
else
    warn "no chrome binary in the image; rebuild the image (install-browser chrome)"
fi

if [ -d /tmp/opencode/playwright-mcp ] && [ -w /tmp/opencode/playwright-mcp ]; then
    ok "/tmp/opencode/playwright-mcp is writable"
else
    warn "/tmp/opencode/playwright-mcp is missing or not writable; recreate it or point --output-dir elsewhere"
fi
```

### [build.sh](./build.sh)

```bash
#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

IMAGE="${OPENCODE_SANDBOX_IMAGE:-opencode-sandbox:local}"
PLAYWRIGHT_MCP_VERSION="${PLAYWRIGHT_MCP_VERSION:-0.0.82}"

podman build --format docker -f Containerfile -t "$IMAGE" .

# Smoke test: a one-shot container with a throwaway tmpfs home and project
# dir (no opencode-home volume, so nothing is polluted) and the same
# hardening as the run wrapper. The playwright MCP entry goes into a temp
# project config; the user's opencode.json stays user-owned and is
# untouched. OpenCode v2 uses mcp.servers.<name>; the legacy mcp.<name>
# shape is not what `opencode mcp list` reads here.
SMOKE_CONFIG='{"mcp":{"servers":{"playwright":{"type":"local","command":["npx","-y","@playwright/mcp@'"$PLAYWRIGHT_MCP_VERSION"'","--headless"]}}}}'

podman run --rm \
    --userns keep-id:uid=1000,gid=1000 \
    --user 1000:1000 \
    --cap-drop=ALL \
    --security-opt no-new-privileges:true \
    --read-only \
    --tmpfs /tmp:rw,exec,nosuid,size=512m \
    --tmpfs /run:rw,noexec,nosuid,size=64m \
    --tmpfs /var/tmp:rw,noexec,nosuid,size=256m \
    --mount type=tmpfs,destination=/home/sandbox,tmpfs-size=1g,tmpfs-mode=1777 \
    --mount type=tmpfs,destination=/work,tmpfs-size=64m,tmpfs-mode=1777 \
    --pids-limit 512 \
    --memory 4g \
    -e HOME=/home/sandbox \
    -e NVM_DIR=/home/sandbox/.nvm \
    -e NVM_SOURCE=/opt/nvm \
    -e SHELL=/bin/bash \
    -e BASH_ENV=/etc/opencode-sandbox/bash_env \
    -e SMOKE_CONFIG="$SMOKE_CONFIG" \
    --entrypoint /bin/bash \
    "$IMAGE" -c '
        set -euo pipefail
        mkdir -p "$HOME/.config/opencode" /tmp/opencode/playwright-mcp
        printf "%s\n" "$SMOKE_CONFIG" > /work/opencode.json

        echo "--- preflight ---"
        opencode-sandbox-preflight

        echo "--- opencode mcp list ---"
        # The background service boots a new location asynchronously; the
        # first mcp list on a fresh location can report "No MCP servers
        # configured" even when everything is fine. Retry before failing.
        mcp_output=""
        mcp_exit=0
        for _ in 1 2 3 4 5; do
            mcp_exit=0
            mcp_output="$(opencode mcp list)" || mcp_exit=$?
            printf "%s\n" "$mcp_output"
            if printf "%s\n" "$mcp_output" | grep -q "✓ playwright"; then
                break
            fi
            sleep 5
        done
        if [ "$mcp_exit" -ne 0 ]; then
            echo "smoke test failed: opencode mcp list exited ${mcp_exit}" >&2
            exit 1
        fi
        printf "%s\n" "$mcp_output" | grep -q "✓ playwright" || {
            echo "smoke test failed: playwright MCP did not connect" >&2
            exit 1
        }
        echo "smoke test passed: playwright MCP connected"
    '
```

### [opencode-sandbox](./opencode-sandbox)

```bash
#!/usr/bin/env bash
set -euo pipefail

IMAGE="${OPENCODE_SANDBOX_IMAGE:-opencode-sandbox:local}"
VOLUME="${OPENCODE_SANDBOX_VOLUME:-opencode-home}"

if ! command -v podman >/dev/null 2>&1; then
    echo "error: podman is required" >&2
    exit 1
fi

PROJECT="${1:-$PWD}"
if [ "$#" -gt 0 ]; then
    shift
fi

# Allow: opencode-sandbox /path/to/project -- --opencode-flag
if [ "${1:-}" = "--" ]; then
    shift
fi

if [ ! -d "$PROJECT" ]; then
    echo "error: project directory does not exist: $PROJECT" >&2
    exit 1
fi

PROJECT="$(realpath "$PROJECT")"

# Don't fail if the named volume already exists.
if ! podman volume inspect "$VOLUME" >/dev/null 2>&1; then
    podman volume create "$VOLUME" >/dev/null
fi

# keep-id:uid=1000,gid=1000 maps the host user (whatever UID/GID) onto
# 1000 inside the container. The image and the home volume stay owned
# by 1000, and files written to /work map back to the host user.
exec podman run --rm -it \
    --name "opencode-sandbox-$$" \
    --userns keep-id:uid=1000,gid=1000 \
    --user 1000:1000 \
    --cap-drop=ALL \
    --security-opt no-new-privileges:true \
    --read-only \
    --tmpfs /tmp:rw,exec,nosuid,size=512m \
    --tmpfs /run:rw,noexec,nosuid,size=64m \
    --tmpfs /var/tmp:rw,noexec,nosuid,size=256m \
    --pids-limit 512 \
    --memory 4g \
    -e HOME=/home/sandbox \
    -e NVM_DIR=/home/sandbox/.nvm \
    -e NVM_SOURCE=/opt/nvm \
    -e SHELL=/bin/bash \
    -e BASH_ENV=/etc/opencode-sandbox/bash_env \
    -v "$VOLUME:/home/sandbox" \
    -v "$PROJECT:/work" \
    -w /work \
    "$IMAGE" \
    /work \
    "$@"
```
