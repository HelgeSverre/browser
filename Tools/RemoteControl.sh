#!/bin/bash
# Check remote control in the bundled app: start it, and drive it with a client that shares no code with it.
#
#   Tools/RemoteControl.sh [<executable>]   default: dist/Browser.app/Contents/MacOS/Browser
#
# Runs agent/check-remote-control.swift against the app with windows and with --headless, each with a
# fresh profile, then checks that a normal launch opens no port. It does not build the app.
set -euo pipefail
cd "$(dirname "$0")/.."

browser=${1:-dist/Browser.app/Contents/MacOS/Browser}
[[ -x $browser ]] || { echo "Missing $browser" >&2; exit 1; }
work=$(mktemp -d)
app=
stop() {
    [[ -n $app ]] || return 0
    kill "$app" 2>/dev/null || true
    for _ in {1..50}; do kill -0 "$app" 2>/dev/null || break; sleep 0.1; done
    kill -9 "$app" 2>/dev/null || true
    app=
}
trap 'stop; rm -rf "$work"' EXIT

start() {
    mkdir "$work/$1"
    "$browser" --profile="$work/$1" "${@:2}" >"$work/$1.log" 2>&1 &
    app=$!
    disown  # Keeps Bash from reporting that it ended.
}
fail() {
    echo "$1: $2" >&2
    cat "$work/$1.log" >&2
    exit 1
}

ports() { lsof -a -nP -p "$app" -iTCP -sTCP:LISTEN -Fn 2>/dev/null | sed -n 's/^n//p' || true; }

swiftc -O agent/check-remote-control.swift -o "$work/client"

for mode in windows headless; do
    echo "== $mode"
    if [[ $mode == headless ]]; then
        start "$mode" --headless --remote-debugging-port=0
    else
        start "$mode" --remote-debugging-port=0
    fi
    file=$work/$mode/DevToolsActivePort
    for _ in {1..300}; do
        [[ ! -s $file ]] || break
        kill -0 "$app" 2>/dev/null || fail "$mode" "The app ended before it opened a port"
        sleep 0.1
    done
    [[ -s $file ]] || fail "$mode" "No port after 30 seconds"
    port=$(head -n 1 "$file")
    [[ $(ports) == "127.0.0.1:$port" ]] || fail "$mode" "Expected only 127.0.0.1:$port, found: $(ports)"
    "$work/client" "$port" || fail "$mode" "The client failed"
    stop
done

echo "== normal launch"
start normal
sleep 5
kill -0 "$app" 2>/dev/null || fail normal "The app ended"
[[ ! -e $work/normal/DevToolsActivePort ]] || fail normal "The app wrote a port file"
[[ -z $(ports) ]] || fail normal "The app listens: $(ports)"
echo "No open port"
