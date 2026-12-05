#!/bin/bash
# Open a microphone request pattern in a throwaway, headless Firefox or Zen and show what Apple's
# voice-processing unit did (from the macOS log). Uses a temporary profile; your normal profile and
# open browser windows are not touched. Nothing is recorded; only levels are measured.
#
# usage: run-repro.sh <stock|ext> <mode>
#   stock = browser as shipped, ext = with this repo's extension installed
#   mode  = two | raw-then-processed | aec-no-ns | agc-only | raw-only | apply | single (see test.html)
# env:   BROWSER_APP     browser to test (default: /Applications/Zen.app if present, else Firefox.app)
#        REPRO_TMP       where to put the temporary profile (default: $TMPDIR)
#        REPRO_EXTRA_PREFS  extra user_pref(...) lines for the temporary profile
set -uo pipefail
VARIANT="${1:?stock|ext}"
MODE="${2:?mode, see test.html}"
HERE="$(cd "$(dirname "$0")" && pwd)"
EXT_SRC="$HERE/../../extension"
if [ -n "${BROWSER_APP:-}" ]; then
  APP="$BROWSER_APP"
elif [ -d /Applications/Zen.app ]; then
  APP=/Applications/Zen.app
else
  APP=/Applications/Firefox.app
fi
APP_NAME="$(basename "$APP" .app)"
BINARY="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist" 2>/dev/null)"
TMPROOT="${REPRO_TMP:-${TMPDIR:-/tmp}}"
WORK="$(mktemp -d "${TMPROOT%/}/mic-repro.XXXXXX")"
PROFILE="$WORK/profile"
REPORT="$WORK/report.jsonl"
mkdir -p "$PROFILE"
: > "$REPORT"

abort() { echo "ABORT: $*"; rm -rf "$WORK"; exit 3; }
[ -n "$BINARY" ] || abort "$APP is not a browser app bundle"

# Guard 1: starting the browser installs an update that is waiting for a restart, under any browser
# window you have open. Never trigger that.
STATUS="$HOME/Library/Caches/Mozilla/updates/Applications/$APP_NAME/updates/0/update.status"
if [ -f "$STATUS" ] && grep -q -i -E '^(pending|applied|applying)' "$STATUS"; then
  abort "$APP_NAME has an update waiting to be installed ($(cat "$STATUS")). Restart it first."
fi

# Guard 2: do not open the microphone while something else is using an audio input (a call?).
[ -x "$HERE/mic-in-use" ] || swiftc -O -o "$HERE/mic-in-use" "$HERE/mic-in-use.swift" || abort "could not build mic-in-use"
BUSY="$("$HERE/mic-in-use")" || abort "an audio input is in use right now: $BUSY"

MPORT="$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
cat > "$PROFILE/user.js" <<EOF
user_pref("marionette.port", $MPORT);
user_pref("media.navigator.permission.disabled", true);
user_pref("media.navigator.streams.fake", false);
user_pref("media.autoplay.default", 0);
user_pref("media.autoplay.blocking_policy", 0);
user_pref("xpinstall.signatures.required", false);
user_pref("app.update.disabledForTesting", true);
user_pref("app.update.auto", false);
user_pref("browser.shell.checkDefaultBrowser", false);
user_pref("browser.aboutwelcome.enabled", false);
user_pref("zen.welcome-screen.seen", true);
user_pref("datareporting.policy.dataSubmissionEnabled", false);
user_pref("datareporting.healthreport.uploadEnabled", false);
user_pref("toolkit.telemetry.reportingpolicy.firstRun", false);
user_pref("browser.startup.homepage_override.mstone", "ignore");
EOF
if [ -n "${REPRO_EXTRA_PREFS:-}" ]; then
  printf '%s\n' "$REPRO_EXTRA_PREFS" >> "$PROFILE/user.js"
  echo "extra prefs: $REPRO_EXTRA_PREFS"
fi

XPI=""
if [ "$VARIANT" = "ext" ]; then
  XPI="$WORK/extension-test.xpi"
  (cd "$EXT_SRC" && zip -q -r -X "$XPI" . -x '.*')
fi

python3 -I "$HERE/server.py" "$REPORT" "$WORK/port" &
SERVER=$!
for _ in $(seq 1 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
PORT="$(cat "$WORK/port")"

cleanup() {
  pkill -f "$WORK/profile" 2>/dev/null
  kill "$SERVER" 2>/dev/null
  wait "$SERVER" 2>/dev/null
}
trap cleanup EXIT

START="$(date '+%Y-%m-%d %H:%M:%S')"
# Launched through LaunchServices so macOS attributes microphone use to the browser (which needs
# microphone permission already), not to the terminal.
/usr/bin/open -n -g -j -a "$APP" --env MOZ_HEADLESS=1 --args --headless --marionette --no-remote --profile "$PROFILE" about:blank \
  || abort "could not launch $APP"
BPID=""
for _ in $(seq 1 80); do
  BPID="$(pgrep -f "MacOS/$BINARY .*--profile $PROFILE" | head -1)"
  [ -n "$BPID" ] && break
  sleep 0.25
done
[ -n "$BPID" ] || abort "the throwaway $APP_NAME instance did not start"

if [ -n "$XPI" ]; then
  python3 -I "$HERE/drive.py" "$MPORT" "http://127.0.0.1:$PORT/test.html?mode=$MODE" "$REPORT" 60 "$XPI" permanent 2>&1 | tail -4
else
  python3 -I "$HERE/drive.py" "$MPORT" "http://127.0.0.1:$PORT/test.html?mode=$MODE" "$REPORT" 60 2>&1 | tail -4
fi
for _ in $(seq 1 40); do pgrep -f "$WORK/profile" >/dev/null || break; sleep 0.25; done
cleanup
trap - EXIT
sleep 2
END="$(date '+%Y-%m-%d %H:%M:%S')"

echo "=== $APP_NAME variant=$VARIANT mode=$MODE  pid $BPID  $START -> $END"
echo "--- page report"
python3 -I - "$REPORT" <<'EOF'
import json, sys, time
for line in open(sys.argv[1]):
    try:
        o = json.loads(line)
    except Exception:
        print("  ?", line.strip()); continue
    o.pop("mode", None)
    ua = o.pop("ua", None)
    w = o.pop("w", 0) / 1000.0
    step = o.pop("step", "?")
    stamp = time.strftime("%H:%M:%S", time.localtime(w)) + (".%03d" % int((w % 1) * 1000))
    if ua:
        o["gecko"] = ua.split("rv:")[-1].split(")")[0]
    print("  %s  %-9s %s" % (stamp, step, json.dumps(o) if o else ""))
EOF

/usr/bin/log show --start "$START" --end "$END" --style compact \
  --predicate "processID == $BPID AND subsystem == \"com.apple.coreaudio\" AND (category == \"VoiceProcessor\" OR category == \"aid\")" \
  2>/dev/null | grep -E '^20' > "$WORK/coreaudio.log"

echo "--- voice-processing unit: bypass / gain-control switches (none = unit not used)"
grep -E "value of property (0 'Bypass_Voice_Processing'|2 'Enable_Acoustic_Gain_Control') is|voice processing is" "$WORK/coreaudio.log" \
  | sed -E "s/^[0-9-]+ ([0-9:.]+) .*\] (value of property [0-9]+ )?/  \1  /" | uniq -f 1
echo "--- 10-second level reports from the unit (hwmic = raw mic in, ulout = handed to the browser)"
grep -E "RTAID" "$WORK/coreaudio.log" | grep -E "node=(hwmic|ulout)" | grep "rms:" \
  | sed -E 's/^[0-9-]+ ([0-9:]+)\.[0-9]+ .*node=([a-z]+) .*-- \[ (.*) \]$/  \1  \2  \3/' | cut -c1-170
rm -rf "$WORK"
