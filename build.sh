#!/bin/sh
set -eu

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_BUNDLE="${APP_BUNDLE:-$HOME/Applications/SystemAudioRecorder.app}"
BUNDLE_ID="${BUNDLE_ID:-}"
CLI_INSTALL_DIR="${CLI_INSTALL_DIR:-$HOME/bin}"
CERT_NAME="${CERT_NAME:-SystemAudioRecorder Local}"

UNIVERSAL=0
INSTALL_CLI=0
SETUP_CERT=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Builds and signs SystemAudioRecorder.app (macOS 14.2+).

Options:
  --universal     Build a Universal Binary (arm64 + x86_64)
  --install-cli   Install the 'record-audio' CLI wrapper to \$CLI_INSTALL_DIR (default: ~/bin)
  --setup-cert    Create a local self-signed code-signing cert so TCC permissions persist across rebuilds
  -h, --help      Show this help message

Environment overrides:
  APP_BUNDLE         Destination .app bundle path (default: ~/Applications/SystemAudioRecorder.app)
  BUNDLE_ID          Custom CFBundleIdentifier (default: org.systemaudiorecorder.app)
  CODESIGN_IDENTITY  Signing identity for codesign (auto-detected if unset)
  CLI_INSTALL_DIR    Install directory for --install-cli (default: ~/bin)
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --universal)   UNIVERSAL=1 ;;
        --install-cli) INSTALL_CLI=1 ;;
        --setup-cert)  SETUP_CERT=1 ;;
        -h|--help)     usage; exit 0 ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
    shift
done

if [ "$SETUP_CERT" -eq 1 ]; then
    TMP_CERT_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_CERT_DIR"' EXIT
    cat > "$TMP_CERT_DIR/cert.cnf" <<EOF
[req]
distinguished_name = req_dn
x509_extensions = v3_codesign
prompt = no

[req_dn]
CN = $CERT_NAME

[v3_codesign]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
EOF
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
        -keyout "$TMP_CERT_DIR/key.pem" \
        -out "$TMP_CERT_DIR/cert.pem" \
        -config "$TMP_CERT_DIR/cert.cnf" 2>/dev/null

    # OpenSSL 3+ needs -legacy for macOS Keychain import; stock macOS LibreSSL does not accept -legacy
    if openssl pkcs12 -help 2>&1 | grep -q -- '-legacy'; then
        openssl pkcs12 -export -legacy -passout pass:temp \
            -inkey "$TMP_CERT_DIR/key.pem" \
            -in "$TMP_CERT_DIR/cert.pem" \
            -out "$TMP_CERT_DIR/cert.p12" 2>/dev/null
    else
        openssl pkcs12 -export -passout pass:temp \
            -inkey "$TMP_CERT_DIR/key.pem" \
            -in "$TMP_CERT_DIR/cert.pem" \
            -out "$TMP_CERT_DIR/cert.p12" 2>/dev/null
    fi

    security import "$TMP_CERT_DIR/cert.p12" \
        -k "$HOME/Library/Keychains/login.keychain-db" \
        -P temp -T /usr/bin/codesign
    echo "Imported '$CERT_NAME' into login keychain."
    echo "To make macOS trust it for code signing (so TCC permissions survive rebuilds):"
    echo "  1. Open Keychain Access -> login -> Certificates -> double-click '$CERT_NAME'"
    echo "  2. Expand Trust -> set 'Code Signing' to 'Always Trust'"
    echo "  3. Re-run: $SRC_DIR/build.sh"
    exit 0
fi

CONTENTS="$APP_BUNDLE/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
BIN="$MACOS/SystemAudioRecorder"

mkdir -p "$MACOS" "$RESOURCES"
cp "$SRC_DIR/Info.plist" "$CONTENTS/Info.plist"
if [ -n "$BUNDLE_ID" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$CONTENTS/Info.plist"
fi

BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT

swift "$SRC_DIR/make_icon.swift" "$BUILD_TMP/AppIcon.iconset"
iconutil -c icns "$BUILD_TMP/AppIcon.iconset" -o "$RESOURCES/AppIcon.icns"

compile_arch() {
    ARCH_TARGET="$1"
    OUT_BIN="$2"
    swiftc -O \
        -target "${ARCH_TARGET}-apple-macosx14.2" \
        -framework SwiftUI \
        -framework AppKit \
        -framework CoreAudio \
        -framework AudioToolbox \
        -framework AVFoundation \
        -framework Carbon \
        -framework Foundation \
        "$SRC_DIR/RecorderEngine.swift" \
        "$SRC_DIR/AudioPlayer.swift" \
        "$SRC_DIR/CLI.swift" \
        "$SRC_DIR/GUI.swift" \
        "$SRC_DIR/main.swift" \
        -o "$OUT_BIN"
}

# Unlink previous executable inode first so an already-running instance isn't corrupted in-place
rm -f "$BIN"

if [ "$UNIVERSAL" -eq 1 ]; then
    compile_arch arm64 "$BUILD_TMP/bin-arm64"
    compile_arch x86_64 "$BUILD_TMP/bin-x86_64"
    lipo -create "$BUILD_TMP/bin-arm64" "$BUILD_TMP/bin-x86_64" -output "$BIN"
else
    compile_arch "$(uname -m)" "$BIN"
fi

# Pick a stable code-signing identity if available so macOS TCC preserves System Audio Recording permission across rebuilds
SIGN_ID="${CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
    IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    if printf '%s\n' "$IDENTITIES" | grep -q "\"$CERT_NAME\""; then
        SIGN_ID="$CERT_NAME"
    elif printf '%s\n' "$IDENTITIES" | grep -q "Apple Development:"; then
        SIGN_ID="$(printf '%s\n' "$IDENTITIES" | awk -F'"' '/Apple Development:/ {print $2; exit}')"
    elif printf '%s\n' "$IDENTITIES" | grep -q "Developer ID Application:"; then
        SIGN_ID="$(printf '%s\n' "$IDENTITIES" | awk -F'"' '/Developer ID Application:/ {print $2; exit}')"
    else
        SIGN_ID="-"
    fi
fi

codesign --force --deep --sign "$SIGN_ID" "$APP_BUNDLE"
echo "Built and signed ($SIGN_ID): $APP_BUNDLE"

if [ "$INSTALL_CLI" -eq 1 ]; then
    mkdir -p "$CLI_INSTALL_DIR"
    cp "$SRC_DIR/record-audio" "$CLI_INSTALL_DIR/record-audio"
    chmod +x "$CLI_INSTALL_DIR/record-audio"
    echo "Installed CLI wrapper: $CLI_INSTALL_DIR/record-audio"
fi

if [ "$SIGN_ID" = "-" ]; then
    echo "Tip: Ad-hoc signing resets System Audio Recording permission on rebuilds."
    echo "     Run '$SRC_DIR/build.sh --setup-cert' once for a persistent local signing identity."
fi
