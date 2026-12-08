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
