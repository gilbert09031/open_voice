# Shared by install.sh and uninstall.sh. Sourced, not run.
BUNDLE_ID="local.voiceinput.app"
INSTALL_DIR="${VOICEINPUT_INSTALL_DIR:-$HOME/Applications}"
INSTALLED="$INSTALL_DIR/VoiceInput.app"

# Refuse to replace or delete something that is not this app.
require_ours() {
    local id
    id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null || true)"
    if [[ -L "$1" || "$id" != "$BUNDLE_ID" ]]; then
        echo "error: $1 is not VoiceInput (bundle id '${id:-none}'); leaving it alone" >&2
        exit 1
    fi
}

# PIDs whose executable is exactly the given bundle's binary.
pids_of() {
    local exe="$1/Contents/MacOS/VoiceInput"
    ps -axww -o pid=,command= | awk -v exe="$exe" '
        { pid = $1; sub(/^[ \t]*[0-9]+[ \t]+/, "") }
        $0 == exe || index($0, exe " ") == 1 { print pid }'
}

# Ask the app to quit (so it can clean up its child processes), then SIGTERM.
quit_app() {
    local pids pid
    pids="$(pids_of "$1")"
    [[ -z "$pids" ]] && return 0
    echo "Quitting the running copy at $1"
    for pid in $pids; do
        osascript -l JavaScript -e "ObjC.import('AppKit');
            const a = \$.NSRunningApplication.runningApplicationWithProcessIdentifier($pid);
            if (!a.isNil()) a.terminate;" >/dev/null 2>&1 || true
    done
    wait_gone "$1" && return 0
    for pid in $(pids_of "$1"); do kill -TERM "$pid" 2>/dev/null || true; done
    wait_gone "$1" && return 0
    echo "error: VoiceInput is still running; quit it and try again" >&2
    exit 1
}

wait_gone() {
    local i
    for i in $(seq 30); do
        [[ -z "$(pids_of "$1")" ]] && return 0
        sleep 0.1
    done
    return 1
}
