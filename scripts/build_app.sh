#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/WhisperFlow.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
HELPERS_DIR="$CONTENTS_DIR/Helpers"
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

INFO_PLIST="$ROOT_DIR/apps/macos/Resources/Info.plist"
VERSION_FILE="$ROOT_DIR/VERSION"
DEFAULT_CERT_NAME="WhisperFlow Dev"
LOGIN_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

APP_VERSION=""
BUILD_NUMBER=""
CREATE_ZIP=0

log() {
    printf '[build_app] %s\n' "$*"
}

die() {
    printf '[build_app] ERROR: %s\n' "$*" >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            [[ $# -ge 2 ]] || die "--version requires a value"
            APP_VERSION="$2"
            shift 2
            ;;
        --build-number)
            [[ $# -ge 2 ]] || die "--build-number requires a value"
            BUILD_NUMBER="$2"
            shift 2
            ;;
        --zip)
            CREATE_ZIP=1
            shift
            ;;
        *)
            die "Unknown option: $1"
            ;;
    esac
done

if [[ -f "$ROOT_DIR/.env" && -z "${SIGN_IDENTITY:-}" ]]; then
    ENV_SIGN_IDENTITY="$(grep -E '^SIGN_IDENTITY=' "$ROOT_DIR/.env" | tail -n 1 | cut -d= -f2- | tr -d '"' | tr -d "'" || true)"
    if [[ -n "$ENV_SIGN_IDENTITY" ]]; then
        SIGN_IDENTITY="$ENV_SIGN_IDENTITY"
    fi
fi

if [[ -z "$APP_VERSION" ]]; then
    if [[ -f "$VERSION_FILE" ]]; then
        APP_VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
    else
        APP_VERSION="0.1.0"
    fi
fi
APP_VERSION="${APP_VERSION#v}"

if [[ -z "$BUILD_NUMBER" ]]; then
    BUILD_NUMBER="$(git -C "$ROOT_DIR" rev-list --count HEAD 2>/dev/null || echo 1)"
fi

if [[ ! -f "$INFO_PLIST" ]]; then
    die "Info.plist not found at $INFO_PLIST"
fi

log "Building WhisperFlow v${APP_VERSION} (build ${BUILD_NUMBER})..."

log "Building Rust worker (release)..."
(cd "$ROOT_DIR" && cargo build --release -p whisper-worker)
WORKER_BIN="$ROOT_DIR/target/release/whisper-worker"
[[ -x "$WORKER_BIN" ]] || die "Expected worker binary at $WORKER_BIN"

log "Building macOS Swift app (release)..."
swift build -c release --package-path "$ROOT_DIR/apps/macos"
SWIFT_BIN_DIR="$(swift build -c release --package-path "$ROOT_DIR/apps/macos" --show-bin-path)"
SWIFT_APP_BIN="$SWIFT_BIN_DIR/WhisperFlowApp"
[[ -x "$SWIFT_APP_BIN" ]] || die "Expected Swift executable at $SWIFT_APP_BIN"

log "Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$HELPERS_DIR" "$FRAMEWORKS_DIR" "$RESOURCES_DIR"

cp "$INFO_PLIST" "$CONTENTS_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$CONTENTS_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$CONTENTS_DIR/Info.plist"

APP_ICON="$ROOT_DIR/apps/macos/Resources/AppIcon.icns"
if [[ -f "$APP_ICON" ]]; then
    cp "$APP_ICON" "$RESOURCES_DIR/AppIcon.icns"
fi

printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"
cp "$SWIFT_APP_BIN" "$MACOS_DIR/WhisperFlow"
chmod 755 "$MACOS_DIR/WhisperFlow"
cp "$WORKER_BIN" "$HELPERS_DIR/whisper-worker"
chmod 755 "$HELPERS_DIR/whisper-worker"

find_sparkle_framework() {
    local candidates=(
        "$SWIFT_BIN_DIR/Sparkle.framework"
        "$ROOT_DIR/apps/macos/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
    )
    for candidate in "${candidates[@]}"; do
        if [[ -d "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done

    local found
    found="$(find "$ROOT_DIR/apps/macos/.build" -name "Sparkle.framework" -type d -maxdepth 7 2>/dev/null | head -n 1 || true)"
    if [[ -n "$found" && -d "$found" ]]; then
        printf '%s\n' "$found"
        return 0
    fi
    return 1
}

SPARKLE_SRC="$(find_sparkle_framework)" || die "Sparkle.framework not found in SwiftPM build artifacts"
log "Embedding Sparkle.framework from $SPARKLE_SRC..."
ditto "$SPARKLE_SRC" "$FRAMEWORKS_DIR/Sparkle.framework"

resolve_dylib_source() {
    local dep="$1"
    local bin="$2"

    if [[ "$dep" == /* && -f "$dep" ]]; then
        printf '%s\n' "$dep"
        return 0
    fi

    local base
    base="$(basename "$dep")"
    local candidates=()

    if [[ -n "${ORT_DYLIB_PATH:-}" ]]; then
        if [[ -f "$ORT_DYLIB_PATH" && "$(basename "$ORT_DYLIB_PATH")" == "$base" ]]; then
            candidates+=("$ORT_DYLIB_PATH")
        elif [[ -d "$ORT_DYLIB_PATH" ]]; then
            candidates+=("$ORT_DYLIB_PATH/$base")
        fi
    fi

    while IFS= read -r rpath; do
        [[ -n "$rpath" ]] || continue
        local expanded="$rpath"
        expanded="${expanded//@executable_path/$(dirname "$bin")}"
        expanded="${expanded//@loader_path/$(dirname "$bin")}"
        candidates+=("$expanded/$base")
    done < <(otool -l "$bin" | awk '/cmd LC_RPATH/{flag=1} flag && /path /{print $2; flag=0}')

    candidates+=(
        "$ROOT_DIR/target/release/$base"
        "$ROOT_DIR/target/release/deps/$base"
        "/opt/homebrew/lib/$base"
        "/usr/local/lib/$base"
    )

    for candidate in "${candidates[@]}"; do
        if [[ -f "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done

    return 1
}

ensure_frameworks_rpath() {
    local bin="$1"
    local target_rpath="@executable_path/../Frameworks"
    if ! otool -l "$bin" | awk '/cmd LC_RPATH/{flag=1} flag && /path /{print $2; flag=0}' | grep -Fxq "$target_rpath"; then
        install_name_tool -add_rpath "$target_rpath" "$bin"
    fi
}

bundle_non_system_dylibs() {
    local bin="$1"
    local deps
    if [[ "$bin" == *.dylib ]]; then
        deps="$(otool -L "$bin" | tail -n +3 | awk '{print $1}')"
    else
        deps="$(otool -L "$bin" | tail -n +2 | awk '{print $1}')"
    fi

    local dep
    while IFS= read -r dep; do
        [[ -n "$dep" ]] || continue
        case "$dep" in
            /System/Library/*|/usr/lib/*|@executable_path/*|@loader_path/*|@rpath/Sparkle.framework/*)
                continue
                ;;
        esac

        local src
        if ! src="$(resolve_dylib_source "$dep" "$bin")"; then
            die "Could not resolve non-system dylib '$dep' required by $bin"
        fi

        local base
        base="$(basename "$dep")"
        mkdir -p "$FRAMEWORKS_DIR"
        if [[ ! -f "$FRAMEWORKS_DIR/$base" ]]; then
            log "Bundling dylib $base from $src"
            cp -L "$src" "$FRAMEWORKS_DIR/$base"
            chmod 755 "$FRAMEWORKS_DIR/$base"
            install_name_tool -id "@rpath/$base" "$FRAMEWORKS_DIR/$base"
        fi

        install_name_tool -change "$dep" "@executable_path/../Frameworks/$base" "$bin"
        ensure_frameworks_rpath "$bin"
    done <<< "$deps"
}

verify_self_contained() {
    local bin="$1"
    local external_deps
    external_deps="$(otool -L "$bin" | tail -n +2 | awk '{print $1}' | grep -Ev '^(/System/Library/|/usr/lib/|@executable_path/|@loader_path/|@rpath/Sparkle\.framework/)' || true)"
    if [[ -n "$external_deps" ]]; then
        die "Binary $bin still references external dylibs:\n$external_deps"
    fi
}

log "Checking and bundling non-system dynamic libraries..."
ensure_frameworks_rpath "$MACOS_DIR/WhisperFlow"
bundle_non_system_dylibs "$HELPERS_DIR/whisper-worker"
bundle_non_system_dylibs "$MACOS_DIR/WhisperFlow"

if [[ -d "$FRAMEWORKS_DIR" ]]; then
    for dylib in "$FRAMEWORKS_DIR"/*.dylib; do
        [[ -f "$dylib" ]] || continue
        bundle_non_system_dylibs "$dylib"
    done
fi

verify_self_contained "$HELPERS_DIR/whisper-worker"
verify_self_contained "$MACOS_DIR/WhisperFlow"

has_valid_identity() {
    local name="$1"
    security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$name\""
}

has_any_identity() {
    local name="$1"
    security find-identity -p codesigning 2>/dev/null | grep -Fq "\"$name\""
}

create_dev_cert() {
    local name="$1"
    local openssl_bin="/usr/bin/openssl"
    if [[ ! -x "$openssl_bin" ]]; then
        openssl_bin="$(command -v openssl || true)"
    fi
    [[ -n "$openssl_bin" ]] || return 1
    [[ -f "$LOGIN_KEYCHAIN" ]] || return 1

    local tmp_dir
    tmp_dir="$(mktemp -d)"
    trap 'rm -rf "$tmp_dir"' RETURN

    cat > "$tmp_dir/cert.cnf" <<EOF
[ req ]
distinguished_name = dn
prompt = no
x509_extensions = v3_codesign

[ dn ]
CN = $name

[ v3_codesign ]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

    "$openssl_bin" req -x509 -newkey rsa:2048 -nodes \
        -keyout "$tmp_dir/key.pem" \
        -out "$tmp_dir/cert.pem" \
        -days 3650 \
        -config "$tmp_dir/cert.cnf" >/dev/null 2>&1 || return 1

    local p12_pass="whisperflow-dev-import"
    "$openssl_bin" pkcs12 -export \
        -inkey "$tmp_dir/key.pem" \
        -in "$tmp_dir/cert.pem" \
        -out "$tmp_dir/dev.p12" \
        -passout "pass:$p12_pass" >/dev/null 2>&1 || return 1

    security import "$tmp_dir/dev.p12" \
        -k "$LOGIN_KEYCHAIN" \
        -P "$p12_pass" \
        -T /usr/bin/codesign >/dev/null 2>&1 || return 1

    return 0
}

sign_item() {
    local identity="$1"
    local target="$2"

    if [[ "$identity" == "Developer ID Application"* ]]; then
        codesign --force --options runtime --timestamp --sign "$identity" "$target"
    else
        codesign --force --sign "$identity" "$target"
    fi
}

sign_bundle() {
    local identity="$1"

    for dylib in "$FRAMEWORKS_DIR"/*.dylib; do
        [[ -f "$dylib" ]] || continue
        sign_item "$identity" "$dylib"
    done

    local sparkle_v="$FRAMEWORKS_DIR/Sparkle.framework/Versions/B"
    if [[ -d "$sparkle_v" ]]; then
        for xpc in "$sparkle_v/XPCServices"/*.xpc; do
            [[ -d "$xpc" ]] || continue
            sign_item "$identity" "$xpc"
        done
        if [[ -f "$sparkle_v/Autoupdate" ]]; then
            sign_item "$identity" "$sparkle_v/Autoupdate"
        fi
        if [[ -d "$sparkle_v/Updater.app" ]]; then
            sign_item "$identity" "$sparkle_v/Updater.app"
        fi
        sign_item "$identity" "$FRAMEWORKS_DIR/Sparkle.framework"
    fi

    sign_item "$identity" "$HELPERS_DIR/whisper-worker"
    sign_item "$identity" "$APP_BUNDLE"
}

SELECTED_IDENTITY=""
USED_ADHOC=0

if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    SELECTED_IDENTITY="$SIGN_IDENTITY"
    log "Signing with SIGN_IDENTITY='$SELECTED_IDENTITY'..."
    sign_bundle "$SELECTED_IDENTITY"
elif [[ -n "${CI:-}" || -n "${GITHUB_ACTIONS:-}" ]]; then
    USED_ADHOC=1
    SELECTED_IDENTITY="-"
    log "CI environment without SIGN_IDENTITY; signing with ad-hoc identity (-)."
    sign_bundle "-"
else
    if ! has_valid_identity "$DEFAULT_CERT_NAME"; then
        if ! has_any_identity "$DEFAULT_CERT_NAME"; then
            log "Codesigning identity '$DEFAULT_CERT_NAME' not found; creating in login keychain..."
            create_dev_cert "$DEFAULT_CERT_NAME" || log "Could not auto-create '$DEFAULT_CERT_NAME' in login keychain."
        fi
    fi

    if has_any_identity "$DEFAULT_CERT_NAME" && sign_bundle "$DEFAULT_CERT_NAME" 2>/dev/null && codesign --verify --deep --strict "$APP_BUNDLE" 2>/dev/null; then
        SELECTED_IDENTITY="$DEFAULT_CERT_NAME"
        log "Signed with local identity '$SELECTED_IDENTITY'."
        if ! has_valid_identity "$DEFAULT_CERT_NAME"; then
            log "Note: '$DEFAULT_CERT_NAME' is in login keychain. For trusted local verification, mark it 'Always Trust' for Code Signing in Keychain Access."
        fi
    else
        USED_ADHOC=1
        SELECTED_IDENTITY="-"
        log "Falling back to ad-hoc signing (codesign --force --sign -)."
        sign_bundle "-"
    fi
fi

log "Verifying code signature..."
codesign --verify --deep --strict "$APP_BUNDLE"

if [[ "$CREATE_ZIP" -eq 1 ]]; then
    ZIP_PATH="$DIST_DIR/WhisperFlow-${APP_VERSION}-arm64.zip"
    rm -f "$ZIP_PATH"
    log "Creating release archive $ZIP_PATH..."
    ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"
fi

if [[ "$USED_ADHOC" -eq 1 ]]; then
    cat <<EOF
[build_app] NOTE: Signed with ad-hoc identity (-).
[build_app] For stable macOS TCC (Microphone / Accessibility) permissions across updates:
[build_app]   1. Create or trust a Code Signing certificate named "$DEFAULT_CERT_NAME" in Keychain Access, OR
[build_app]   2. Re-run with SIGN_IDENTITY="<Your Developer ID or local cert>" bash scripts/build_app.sh
EOF
fi

log "Done: $APP_BUNDLE (v${APP_VERSION}, build ${BUILD_NUMBER}, identity: $SELECTED_IDENTITY)"
