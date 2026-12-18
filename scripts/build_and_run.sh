#!/bin/bash
set -euo pipefail
base="$PWD"
cd "$(dirname "$0")/.."
role=${1:-}
mode=${2:---install}
case "$role" in
    m3|m5) ;;
    *) echo "Usage: $0 m3|m5 [--install|--verify|--test|--remove|--request|--package ZIP|--install-package ZIP SHA256]" >&2; exit 64 ;;
esac
label=io.mithudso.MacCursorJump
app="$HOME/Applications/Mac Cursor Jump.app"
agent="$HOME/Library/LaunchAgents/$label.plist"
exe="$app/Contents/MacOS/MacCursorJump"
domain="gui/$(id -u)"
source_digest() {
    local LC_ALL=C
    shasum -a 256 scripts/build_and_run.sh Sources/*.swift | shasum -a 256 | awk '{print $1}'
}
owned() {
    [[ ! -L "$app" && ! -L "$agent" ]] || return 1
    if [[ -e "$app" ]]; then
        [[ "$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist")" == "$label" ]] || return 1
    fi
    if [[ -e "$agent" ]]; then
        [[ "$(plutil -extract Label raw -o - "$agent")" == "$label" ]] || return 1
        [[ "$(plutil -extract ProgramArguments.2 raw -o - "$agent")" == "$app" ]] || return 1
    fi
}
stop_owned() {
    if launchctl print "$domain/$label" >/dev/null 2>&1; then
        [[ -e "$agent" ]] || exit 71
        launchctl bootout "$domain/$label"
    fi
    local pid
    for pid in $(pgrep -x MacCursorJump || true); do
        if [[ "$(ps -p "$pid" -o comm=)" == "$exe" ]]; then
            kill -TERM "$pid"
            for (( n=0; n<30; n++ )); do
                if ! kill -0 "$pid" 2>/dev/null; then break; fi
                sleep 0.1
            done
            if kill -0 "$pid" 2>/dev/null; then echo "App is still active" >&2; exit 70; fi
        fi
    done
}
if [[ "$mode" == --verify ]]; then
    owned || exit 71
    [[ "$(plutil -extract CursorRole raw -o - "$app/Contents/Info.plist")" == "$role" ]]
    codesign --verify --strict "$app"
    [[ "$(plutil -extract CursorSourceSHA256 raw -o - "$app/Contents/Info.plist")" == "$(source_digest)" ]] || {
        echo "Installed build does not match these sources" >&2; exit 65;
    }
    "$exe" --test
    launchctl print "$domain/$label" >/dev/null
    ps -axo comm= | grep -Fx "$exe"
    exit 0
fi
if [[ "$mode" == --remove ]]; then
    owned || { echo "Different owner or symlink found. Stopping."; exit 71; }
    stop_owned
    if [[ -f "$agent" ]]; then mv "$agent" "$HOME/.Trash/$label-$(date +%s).plist"; fi
    if [[ -d "$app" ]]; then
        mv "$app" "$HOME/.Trash/Mac Cursor Jump-$(date +%s).app"
    fi
    exit 0
fi
case "$mode" in
    --install|--test|--request) ;;
    --package|--install-package)
        zip=${3:-}
        [[ -n "$zip" ]] || exit 64
        [[ "$zip" == /* ]] || zip="$base/$zip"
        if [[ "$mode" == --package ]]; then
            [[ ! -e "$zip" && ! -L "$zip" ]] || { echo "Package already exists" >&2; exit 73; }
        fi ;;
    *) exit 64 ;;
esac
tmp=$(mktemp -d "${TMPDIR:-/tmp}/MacCursorJump.XXXXXX")
cleanup() {
    if [[ "$tmp" == "${TMPDIR:-/tmp}/MacCursorJump."?????? && -d "$tmp" && ! -L "$tmp" ]]; then
        /bin/rm -rf -- "$tmp"
    fi
}
trap cleanup EXIT
stage="$tmp/Mac Cursor Jump.app"
binary="$stage/Contents/MacOS/MacCursorJump"
source_hash=$(source_digest)
if [[ "$mode" == --install-package ]]; then
    # The builder supplies the SHA-256 through the authenticated deployment channel.
    [[ ${4:-} =~ ^[a-f0-9]{64}$ && -f "$zip" ]] || exit 64
    cp "$zip" "$tmp/transfer.zip"
    [[ "$(shasum -a 256 "$tmp/transfer.zip" | awk '{print $1}')" == "$4" ]] || {
        echo "Package checksum mismatch" >&2; exit 65;
    }
    ditto -x -k "$tmp/transfer.zip" "$tmp"
    [[ "$(plutil -extract CursorRole raw -o - "$stage/Contents/Info.plist")" == "$role" &&
       "$(plutil -extract CursorSourceSHA256 raw -o - "$stage/Contents/Info.plist")" == "$source_hash" ]] || {
        echo "Package role or source mismatch" >&2; exit 65;
    }
else
    mkdir -p "$stage/Contents/MacOS"
    xcrun swiftc -swift-version 5 -O -warnings-as-errors \
        -target "$(uname -m)-apple-macosx14.0" Sources/*.swift -o "$binary"
    cat > "$stage/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$label</string>
<key>CFBundleName</key><string>Mac Cursor Jump</string>
<key>CFBundleExecutable</key><string>MacCursorJump</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>2.3.0</string>
<key>CFBundleVersion</key><string>10</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>LSUIElement</key><true/>
<key>NSAppleEventsUsageDescription</key><string>Install and verify left and right TipTap gestures in BetterTouchTool for your Magic Mouse or trackpad.</string>
<key>NSLocalNetworkUsageDescription</key><string>When SSH coordination is enabled, connect to your other Mac to request pointer jumps or check the connection.</string>
<key>CursorSourceSHA256</key><string>$source_hash</string>
<key>CursorRole</key><string>$role</string>
</dict></plist>
PLIST
    plutil -lint "$stage/Contents/Info.plist"
    # Keep CI independent of the login keychain. For a local install, use the
    # same development identity on every update. Never guess between teams.
    identity=-
    if [[ "$mode" != --test ]]; then
        identity=${MCJ_SIGN_IDENTITY:-}
        if [[ -z "$identity" ]]; then
            identity=$(/usr/bin/security find-identity -v -p codesigning |
                awk '/"Apple Development:/ {print $2}')
        fi
        if [[ -z "$identity" && "$mode" != --package ]]; then
            echo "No development identity. Ad hoc updates may require new permission." >&2
            identity=-
        elif [[ ! "$identity" =~ ^[A-Fa-f0-9]{40}$ ]]; then
            echo "Set MCJ_SIGN_IDENTITY to a single code signing certificate fingerprint." >&2
            exit 78
        fi
    fi
    codesign --force --timestamp=none --sign "$identity" "$stage"
fi
if [[ "$mode" == --package || "$mode" == --install-package ]]; then
    codesign --verify --strict -R "=anchor apple generic and identifier \"$label\"" "$stage"
else
    codesign --verify --strict "$stage"
fi
"$binary" --test
[[ "$mode" != --test ]] || exit 0
if [[ "$mode" == --package ]]; then
    ditto -c -k --keepParent "$stage" "$zip"
    shasum -a 256 "$zip"
    exit 0
fi
cat > "$tmp/agent.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array><string>/usr/bin/open</string><string>-g</string><string>$app</string></array>
<key>RunAtLoad</key><true/>
<key>LimitLoadToSessionType</key><string>Aqua</string>
</dict></plist>
PLIST
plutil -lint "$tmp/agent.plist"
owned || { echo "Different owner or symlink found. Stopping."; exit 71; }
if [[ -d "$app" ]]; then
    codesign --verify --strict "$app"
    signature=$(codesign -dv "$app" 2>&1)
    candidate=$(codesign -dv "$stage" 2>&1)
    if [[ "$signature" != *Signature=adhoc* ]]; then
        # Preserve the installed designated requirement across certificate
        # updates. Reject a downgrade before stopping the running copy.
        requirement=$(codesign -d -r- "$app" 2>&1 | sed -n 's/^designated => //p')
        if [[ -z "$requirement" || "$candidate" == *Signature=adhoc* ]] ||
           ! codesign --verify --strict -R "=$requirement" "$stage"; then
            echo "Signing identity changed. Use the original signer or its signed package." >&2
            exit 78
        fi
    fi
    if [[ "$signature" != *Signature=adhoc* || "$candidate" == *Signature=adhoc* ]] &&
       [[ "$(plutil -extract CursorSourceSHA256 raw -o - "$app/Contents/Info.plist" 2>/dev/null)" == "$source_hash" &&
          "$(plutil -extract CursorRole raw -o - "$app/Contents/Info.plist")" == "$role" ]] &&
       cmp -s "$tmp/agent.plist" "$agent" && launchctl print "$domain/$label" >/dev/null 2>&1 &&
       ps -axo comm= | grep -Fx "$exe" >/dev/null; then
        if [[ "$mode" == --request ]]; then "$exe" --command permission; fi
        echo "Running $role already matches. Preserved the current process."
        exit 0
    fi
fi
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
stop_owned
if [[ -d "$app" ]]; then mv "$app" "$tmp/old.app"; fi
if [[ -f "$agent" ]]; then mv "$agent" "$tmp/old.plist"; fi
rollback() {
    set +e
    stop_owned
    [[ ! -e "$app" ]] || mv "$app" "$tmp/failed.app"
    [[ ! -e "$agent" ]] || mv "$agent" "$tmp/failed.plist"
    [[ ! -d "$tmp/old.app" ]] || mv "$tmp/old.app" "$app"
    if [[ -f "$tmp/old.plist" ]]; then
        mv "$tmp/old.plist" "$agent"
        launchctl bootstrap "$domain" "$agent"
    fi
}
trap rollback ERR
mv "$stage" "$app"
mv "$tmp/agent.plist" "$agent"
codesign --verify --strict "$app"
if [[ "$mode" == --request ]]; then /usr/bin/open -g "$app" --args --request; fi
launchctl bootstrap "$domain" "$agent"
for (( n=0; n<60; n++ )); do
    if pgrep -x MacCursorJump >/dev/null; then break; fi
    sleep 0.1
done
sleep 1
ps -axo comm= | grep -Fx "$exe"
launchctl print "$domain/$label" >/dev/null
trap - ERR
echo "Running $role with login item $agent"
