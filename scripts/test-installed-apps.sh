#!/usr/bin/env bash
# Launch every installed third-party application on the connected device through
# DCLActivity, exactly the way the host's own grid does (the install dir's base.apk
# passed as KEY_APK_ASSET_FILE_NAME), and report PASS/FAIL per app.
#
# This is the "works with every installed app" harness: an app passes when, after
# launching it through the loader, the host process is still alive and logcat shows
# no FATAL EXCEPTION during the settle period. Apps with no launcher activity are
# included on purpose: they must be handled gracefully (no crash), not skipped.
#
# Usage:
#   scripts/test-installed-apps.sh [package ...]     # default: every `pm list packages -3` app
#
# Env:
#   ADB_SERIAL   adb -s target; required if more than one device is attached.
#   SETTLE_SECS  per-app watch window before declaring pass (default 10).
#   SCREENSHOTS  1 = capture a screenshot per app into the log dir (default 0).
#
# Output:
#   scripts/logs/installed/<pkg>-<timestamp>.log   full logcat of the app's window
#   scripts/logs/installed/summary-<timestamp>.tsv  one row per app
#   stdout: per-app PASS/FAIL lines + final tally; exit 1 if any app failed.

set -uo pipefail

HOST_PACKAGE="com.mikimn.apkloader"
SETTLE_SECS="${SETTLE_SECS:-10}"
SCREENSHOTS="${SCREENSHOTS:-0}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="$SCRIPT_DIR/logs/installed"
mkdir -p "$LOG_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
SUMMARY="$LOG_DIR/summary-$STAMP.tsv"

ADB=(adb)
if [[ -n "${ADB_SERIAL:-}" ]]; then
    ADB=(adb -s "$ADB_SERIAL")
fi

if [[ "$("${ADB[@]}" devices | grep -cw 'device$')" -eq 0 ]]; then
    echo "No adb device attached (check ADB_SERIAL / adb devices)" >&2
    exit 2
fi

if [[ -z "$("${ADB[@]}" shell pm path "$HOST_PACKAGE" 2>/dev/null)" ]]; then
    echo "Host app $HOST_PACKAGE is not installed (./gradlew installDebug)" >&2
    exit 2
fi

if [[ $# -gt 0 ]]; then
    PACKAGES=("$@")
else
    mapfile -t PACKAGES < <("${ADB[@]}" shell pm list packages -3 | sed 's/^package://' | sort)
fi

launcher_of() { "${ADB[@]}" shell cmd package resolve-activity --brief -c android.intent.category.LAUNCHER "$1" 2>/dev/null | tail -1; }

apk_path_of() { "${ADB[@]}" shell pm path "$1" 2>/dev/null | head -1 | sed 's/^package://'; }

# Where the host's DCLActivity stands at the end of the settle window: resumed, or paused behind
# something it launched (a permission dialog, a second activity). `dumpsys activity top` lists the
# launcher's block first, so this - not a view-tree grep - is the reliable textual render evidence.
top_activity() { "${ADB[@]}" shell dumpsys activity activities 2>/dev/null | grep -m1 -E 'mResumedActivity|mLastPausedActivity.*apkloader'; }

declare -a FAILED=()
TOTAL=0
PASS=0
FAIL=0

echo "== Testing ${#PACKAGES[@]} installed apps through the DCL loader =="

for pkg in "${PACKAGES[@]}"; do
    case "$pkg" in
        "$HOST_PACKAGE"|"$HOST_PACKAGE.test") continue ;;
    esac
    TOTAL=$((TOTAL + 1))
    APK_PATH="$(apk_path_of "$pkg")"
    LAUNCHER="$(launcher_of "$pkg")"
    APP_LOG="$LOG_DIR/$pkg-$STAMP.log"
    {
        echo "# package: $pkg"
        echo "# apk: $APK_PATH"
        echo "# launcher: ${LAUNCHER:-<none>}"
    } > "$APP_LOG"

    if [[ -z "$APK_PATH" ]]; then
        echo "SKIP: $pkg (no APK path - uninstalled?)"
        {
            echo "RESULT: SKIP no apk path"
        } >> "$APP_LOG"
        printf '%s\tSKIP\tno apk path\n' "$pkg" >> "$SUMMARY"
        continue
    fi

    "${ADB[@]}" shell am force-stop "$HOST_PACKAGE" >/dev/null 2>&1
    # Wake the display: a sleeping screen makes screencap return a black frame, and some apps
    # pause rendering while invisible, which weakens both screenshot and view-hierarchy evidence.
    "${ADB[@]}" shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1
    "${ADB[@]}" logcat -c 2>/dev/null

    "${ADB[@]}" shell am start -n "$HOST_PACKAGE/.dcl.DCLActivity" --es apkAssetFileName "$APK_PATH" >> "$APP_LOG" 2>&1

    CRASHED=0
    UNRELATED=""
    for _ in $(seq 1 "$SETTLE_SECS"); do
        sleep 1
        # The crash buffer holds only crashes; a FATAL there that does not name the host
        # package is another app's problem in the same window, not this app's verdict.
        CRASH_TEXT="$("${ADB[@]}" logcat -d -b crash 2>/dev/null)"
        if echo "$CRASH_TEXT" | grep -q "FATAL EXCEPTION"; then
            if echo "$CRASH_TEXT" | grep -q "Process: $HOST_PACKAGE"; then
                CRASHED=1
                break
            else
                UNRELATED="$(echo "$CRASH_TEXT" | grep -m1 'Process:')"
            fi
        fi
    done

    "${ADB[@]}" logcat -d -b crash > "$APP_LOG.full" 2>/dev/null
    cat "$APP_LOG.full" >> "$APP_LOG" && rm -f "$APP_LOG.full"
    TOP="$(top_activity)"
    { echo "---- host task state ----"; top_activity; } >> "$APP_LOG"
    PID="$("${ADB[@]}" shell pidof "$HOST_PACKAGE" 2>/dev/null | tr -d '\r')"

    NOTE=""
    if [[ "$CRASHED" -eq 1 ]]; then
        RESULT="FAIL"
        NOTE="FATAL EXCEPTION in host process"
        FAILED+=("$pkg")
    elif [[ -z "$PID" ]]; then
        RESULT="FAIL"
        NOTE="host process died without FATAL EXCEPTION"
        FAILED+=("$pkg")
    else
        RESULT="PASS"
        NOTE="pid $PID alive; top: ${TOP#*topResumedActivity=}"
        [[ -n "$UNRELATED" ]] && NOTE="$NOTE (unrelated crash in window: $UNRELATED)"
    fi

    if [[ "$SCREENSHOTS" == "1" ]]; then
        "${ADB[@]}" exec-out screencap -p > "$LOG_DIR/$pkg-$STAMP.png" 2>/dev/null
    fi

    {
        echo "RESULT: $RESULT ($NOTE)"
    } >> "$APP_LOG"
    printf '%s\t%s\t%s\t%s\n' "$pkg" "$RESULT" "${LAUNCHER:-<none>}" "$NOTE" >> "$SUMMARY"
    if [[ "$RESULT" == "PASS" ]]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); fi
    echo "$RESULT: $pkg ($NOTE)"
done

echo "== $PASS passed, $FAIL failed, $TOTAL tested. Summary: $SUMMARY =="
if [[ "$FAIL" -gt 0 ]]; then
    echo "Failed apps: ${FAILED[*]}"
    exit 1
fi
