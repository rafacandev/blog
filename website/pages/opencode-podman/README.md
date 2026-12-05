---
title: Sandboxing OpenCode with rootless Podman
description: Recipe for a disposable rootless Podman sandbox on Debian, with nvm, a persistent home volume, and only the project mounted.
order: 100
---

# Sandboxing OpenCode with rootless Podman

One-shot rootless Podman sandbox for [OpenCode](https://opencode.ai): Debian trixie (glibc), `nvm`, a persistent `opencode-home` volume, and only `$PWD` mounted at `/work`.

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
- [build.sh](./build.sh)
- [opencode-sandbox](./opencode-sandbox)

```text
opencode-podman/
├── Containerfile
├── bash_env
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

### BASH_ENV and spawned processes

The entrypoint starts OpenCode through `bash -c`. Non-interactive bash sources `BASH_ENV` (`bash_env`), so nvm puts `node`, `npm`, and `npx` on OpenCode's PATH, and every process OpenCode spawns inherits that PATH.

Tools reach Node in two ways:

| Path | Launch | nvm via |
|------|--------|---------|
| Shell tool | `bash -c` | `BASH_ENV` in its own shell |
| Local MCP server | `spawn("npx", ...)` from OpenCode's Node process | inherited `PATH` from OpenCode |

A local MCP server gets no shell of its own, so it depends entirely on the PATH it inherits. Without nvm on it, the spawn fails before the server starts:

```text
NotFound: ChildProcess.spawn (npx ...)  # ENOENT, npx is not on PATH
```

Check the running container:

```bash
opencode mcp list                               # ✓ for each configured server
tr '\0' '\n' < /proc/1/environ | grep '^PATH='  # includes the active nvm bin dir
```

## Reset

```bash
podman volume inspect opencode-home
opencode auth logout <provider>
podman volume rm opencode-home    # auth, config, DB, history, nvm
```

## Notes and limits

- Not a VM: shares the host kernel. Rootless reduces risk, doesn't remove it.
- Key exfiltration: the agent can read its own credentials and the network is open. Use a dedicated low-limit key.
- Volume poisoning: `/home/sandbox` is writable and persists. Inspect config, plugins, MCP, auth; reset when in doubt.
- No runtime system packages: no `apt-get`, `sudo`, or `/etc` writes. Rebuild the image to add tools.
- Network is unrestricted by design.
- `$PWD` is read-write: `.env`, `.npmrc`, `.git` credentials are exposed. Keep secrets out.
- `nvm` is not a system package manager.
- `BASH_ENV` is a bash feature: anything launched without a shell relies on the PATH it inherits, which is why the entrypoint goes through `bash -c`.
- Playwright MCP: `@playwright/mcp` needs browser binaries and system libs; both must be installed at build time because the rootfs is read-only and there is no root at runtime. Run `playwright install-deps chromium` as root in the Containerfile and `npx -y @playwright/mcp@0.0.82 install-browser chrome-for-testing` in the persistent home on first use; `trixie-slim` otherwise lacks `libglib-2.0.so.0`, `libnss3.so`, `libX11.so.6`, etc. Ensure `--output-dir` points at a directory that exists in the `/tmp` tmpfs.
- `--read-only` protects the image, not `opencode-home` or `/work`.

Stronger boundaries if needed: gVisor, Kata/Firecracker, or a microVM sandbox.

## Versions

Podman 4.9.3 rootless · Debian 13 trixie · OpenCode 2.4.4 · nvm v0.41.0 · user 1000:1000 · image `opencode-sandbox:local`.

## Appendix: file contents

### [Containerfile](./Containerfile)

```dockerfile
# Containerfile for a one-shot rootless Podman sandbox.
# Debian trixie (glibc) instead of Alpine (musl).
FROM debian:trixie-slim

ARG OPENCODE_VERSION=2.4.4
ARG OPENCODE_ASSET=opencode-linux-x64.tar.gz
ARG NVM_VERSION=v0.41.0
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
    && mkdir -p /work /opt/nvm /etc/opencode-sandbox \
    && chown -R 1000:1000 /work /home/sandbox

# Pin OpenCode and use the glibc build, not the musl one.
# Override OPENCODE_ASSET for arm64 (opencode-linux-arm64.tar.gz)
# or pre-AVX2 CPUs (opencode-linux-x64-baseline.tar.gz).
RUN curl -fsSL "https://opencode.ai/files/bin/${OPENCODE_VERSION}/${OPENCODE_ASSET}" \
      | tar -xz -C /usr/local/bin \
    && chmod 0755 /usr/local/bin/opencode

# nvm itself lives in the image; Node versions go into the persistent home volume.
RUN curl -fsSL "https://raw.githubusercontent.com/nvm-sh/nvm/${NVM_VERSION}/install.sh" \
      | NVM_DIR=/opt/nvm PROFILE=/dev/null bash \
    && chmod -R a+rX /opt/nvm \
    && /bin/bash -c 'NVM_DIR=/opt/nvm; . /opt/nvm/nvm.sh; nvm --version'

COPY bash_env /etc/opencode-sandbox/bash_env

ENV HOME=/home/sandbox \
    XDG_CONFIG_HOME=/home/sandbox/.config \
    XDG_DATA_HOME=/home/sandbox/.local/share \
    XDG_STATE_HOME=/home/sandbox/.local/state \
    XDG_CACHE_HOME=/home/sandbox/.cache \
    NVM_DIR=/home/sandbox/.nvm \
    NVM_SOURCE=/opt/nvm \
    SHELL=/bin/bash \
    BASH_ENV=/etc/opencode-sandbox/bash_env \
    NPM_CONFIG_UPDATE_NOTIFIER=false

RUN mkdir -p /home/sandbox/.nvm \
    && chown -R 1000:1000 /home/sandbox \
    && chmod 0644 /etc/opencode-sandbox/bash_env

USER 1000:1000
WORKDIR /work

# bash -c is non-interactive, so BASH_ENV is sourced and nvm puts node/npm/npx
# on OpenCode's PATH, inherited by every process it spawns. Trailing "opencode" is $0.
ENTRYPOINT ["/bin/bash", "-c", "exec opencode \"$@\"", "opencode"]
```

### [bash_env](./bash_env)

```bash
# shellcheck shell=sh
# Sourced by noninteractive bash via BASH_ENV.

export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
export NVM_SOURCE="${NVM_SOURCE:-/opt/nvm}"

# nvm is preinstalled in the image at /opt/nvm.
if [ -s /opt/nvm/nvm.sh ]; then
    . /opt/nvm/nvm.sh
fi

# If an agent installed its own nvm copy in the persistent home, source that too.
if [ -s "$NVM_DIR/nvm.sh" ]; then
    . "$NVM_DIR/nvm.sh"
fi
```

### [build.sh](./build.sh)

```bash
#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

exec podman build --format docker -f Containerfile -t opencode-sandbox:local .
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
