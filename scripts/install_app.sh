#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_APP="$ROOT_DIR/dist/WhisperFlow.app"
TARGET_APP="/Applications/WhisperFlow.app"
SKIP_BUILD=0

log() {
    printf '[install_app] %s\n' "$*"
}

die() {
    printf '[install_app] ERROR: %s\n' "$*" >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-build)
            SKIP_BUILD=1
            shift
            ;;
        *)
            die "Unknown option: $1"
            ;;
    esac
done

if [[ "$SKIP_BUILD" -eq 0 ]]; then
    bash "$ROOT_DIR/scripts/build_app.sh"
fi

[[ -d "$DIST_APP" ]] || die "Built app not found at $DIST_APP"

if pgrep -x WhisperFlow >/dev/null 2>&1; then
    log "Stopping running WhisperFlow..."
    osascript -e 'quit app "WhisperFlow"' >/dev/null 2>&1 || true
    sleep 1
    pkill -x WhisperFlow >/dev/null 2>&1 || true
fi

log "Installing to $TARGET_APP..."
rm -rf "$TARGET_APP"
ditto "$DIST_APP" "$TARGET_APP"

log "Verifying installed bundle signature..."
codesign --verify --deep --strict "$TARGET_APP"

if ! security find-identity -v -p codesigning 2>/dev/null | grep -Fq '"WhisperFlow Dev"'; then
    if security find-identity -p codesigning 2>/dev/null | grep -Fq '"WhisperFlow Dev"'; then
        cat <<'EOF'
[install_app] TIP: 'WhisperFlow Dev' is not yet marked as trusted in Keychain.
[install_app] To keep Microphone, Accessibility, and Keychain permissions across updates without prompts:
[install_app]   Open Keychain Access -> login -> Certificates -> WhisperFlow Dev -> Trust -> Code Signing: Always Trust
EOF
    fi
fi

log "Launching $TARGET_APP..."
open "$TARGET_APP"
log "Installed and launched $TARGET_APP"
