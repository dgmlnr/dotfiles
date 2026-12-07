#!/usr/bin/env bash
# Tests for private_dot_local/bin/executable_chrome-wayland-check.
#
# Every command the script calls (pacman, notify-send, Chrome) is a stub on PATH,
# and every directory is a throwaway under mktemp -d, so no real Chrome starts and
# no real state or flags file is read or written.
#
# Run: bash tests/chrome-wayland-check.test.sh
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/private_dot_local/bin/executable_chrome-wayland-check
VERSIONS=$'google-chrome 158.0.8127.88-1\nmesa 1:26.3.1-3'
pass=0
fail=0

check() { # name, command...
	local name=$1
	shift
	if "$@"; then
		pass=$((pass + 1))
		echo "ok   $name"
	else
		fail=$((fail + 1))
		echo "FAIL $name"
	fi
}

setup() {
	T=$(mktemp -d)
	mkdir -p "$T/bin" "$T/config" "$T/state" "$T/run" "$T/home"
	printf '%s\n' "$VERSIONS" > "$T/versions"
	cat > "$T/bin/pacman" <<'SH'
#!/bin/sh
if [ -e "$STUB_DIR/pacman-fails" ]; then echo "error: package 'mesa' was not found" >&2; exit 1; fi
cat "$STUB_DIR/versions"
SH
	cat > "$T/bin/notify-send" <<'SH'
#!/bin/sh
printf '%s|' "$@" >> "$STUB_DIR/notifications"
echo >> "$STUB_DIR/notifications"
SH
	# Like Chrome: writes DevToolsActivePort once it is up, logs GPU process crashes on
	# stderr, and leaves a child process that carries the profile path.
	cat > "$T/bin/fake-chrome" <<'SH'
#!/bin/sh
echo "$*" >> "$STUB_DIR/chrome-calls"
for a in "$@"; do case $a in --user-data-dir=*) dir=${a#--user-data-dir=} ;; esac; done
bash -c 'exec -a "$0" sleep 300' "fake-gpu-process --user-data-dir=$dir" > /dev/null 2>&1 &
[ -e "$STUB_DIR/chrome-never-ready" ] || printf '0\n/devtools/browser/fake\n' > "$dir/DevToolsActivePort"
i=0
while [ "$i" -lt "$(cat "$STUB_DIR/crashes" 2> /dev/null || echo 0)" ]; do
	echo "[1:1:1207/1.1:ERROR:content/browser/gpu/gpu_process_host.cc:1042] GPU process exited unexpectedly: exit_code=132" >&2
	i=$((i + 1))
done
while :; do sleep 1; done
SH
	chmod +x "$T/bin/"*
	# A process of another Chrome profile, which the check must leave alone.
	# One process (exec -a), so killing its PID leaves no orphan holding the output open.
	bash -c 'exec -a "$0" sleep 300' "decoy --user-data-dir=$T/decoy-profile" > /dev/null 2>&1 &
	DECOY=$!
}

teardown() {
	kill "$DECOY" 2> /dev/null
	pkill -f -- "--user-data-dir=$T/" 2> /dev/null
	rm -rf -- "$T"
}

flags_x11() { printf '# workaround\n--ozone-platform=x11\n' > "$T/config/chrome-flags.conf"; }

run_check() { # extra env assignments...
	env -i PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" STUB_DIR="$T" \
		XDG_CONFIG_HOME="$T/config" XDG_STATE_HOME="$T/state" XDG_RUNTIME_DIR="$T/run" \
		DBUS_SESSION_BUS_ADDRESS=unix:path=/dev/null \
		CHROME_WAYLAND_CHECK_CHROME="$T/bin/fake-chrome" CHROME_WAYLAND_CHECK_SECONDS=1 \
		CHROME_WAYLAND_CHECK_START_TIMEOUT=2 "$@" sh "$SCRIPT" > "$T/out" 2>&1
	STATUS=$?
}

state() { cat "$T/state/chrome-wayland-check/tested" 2> /dev/null; }
notified() { grep -qF -- "$1" "$T/notifications" 2> /dev/null; }
no_notification() { [ ! -s "$T/notifications" ]; }
chrome_not_started() { [ ! -e "$T/chrome-calls" ]; }
profile_gone() { [ -z "$(ls -A "$T/run")" ]; }
own_processes_gone() { ! pgrep -f -- "--user-data-dir=$T/run/" > /dev/null; }
decoy_alive() { kill -0 "$DECOY" 2> /dev/null; }

test_no_flags_file_does_nothing() {
	setup
	run_check WAYLAND_DISPLAY=wayland-1
	check "no flags file: exit 0" [ "$STATUS" -eq 0 ]
	check "no flags file: Chrome not started" chrome_not_started
	check "no flags file: no notification" no_notification
	check "no flags file: no state written" [ -z "$(state)" ]
	teardown
}

test_flags_file_without_x11_line_does_nothing() {
	setup
	printf '# --ozone-platform=x11\n--password-store=basic\n' > "$T/config/chrome-flags.conf"
	run_check WAYLAND_DISPLAY=wayland-1
	check "flags without the x11 line: exit 0" [ "$STATUS" -eq 0 ]
	check "flags without the x11 line: Chrome not started" chrome_not_started
	check "flags without the x11 line: no notification" no_notification
	teardown
}

test_versions_already_tested_does_nothing() {
	setup
	flags_x11
	mkdir -p "$T/state/chrome-wayland-check"
	printf '%s\n' "$VERSIONS" > "$T/state/chrome-wayland-check/tested"
	run_check WAYLAND_DISPLAY=wayland-1
	check "same versions: exit 0" [ "$STATUS" -eq 0 ]
	check "same versions: Chrome not started" chrome_not_started
	check "same versions: no notification" no_notification
	teardown
}

test_new_versions_and_crashes_reports_still_broken() {
	setup
	flags_x11
	mkdir -p "$T/state/chrome-wayland-check"
	printf 'google-chrome 152.0.7977.64-1\nmesa 1:26.2.1-1\n' > "$T/state/chrome-wayland-check/tested"
	echo 3 > "$T/crashes"
	run_check WAYLAND_DISPLAY=wayland-1
	check "crashes: exit 0" [ "$STATUS" -eq 0 ]
	check "crashes: Chrome started on Wayland" grep -qF -- '--ozone-platform=wayland' "$T/chrome-calls"
	check "crashes: Chrome started with a throwaway profile" grep -qF -- "--user-data-dir=$T/run/chrome-wayland-check." "$T/chrome-calls"
	check "crashes: still-broken notification" notified "Chrome still crashes on Wayland"
	check "crashes: notification names both versions and the count" \
		notified "Chrome 158.0.8127.88-1, Mesa 1:26.3.1-3: the GPU process crashed 3 time(s)"
	check "crashes: state holds the tested versions" [ "$(state)" = "$VERSIONS" ]
	check "crashes: flags file kept" grep -qx -- '--ozone-platform=x11' "$T/config/chrome-flags.conf"
	check "crashes: throwaway profile removed" profile_gone
	check "crashes: its Chrome processes stopped" own_processes_gone
	check "crashes: another profile's process untouched" decoy_alive
	teardown
}

test_new_versions_without_crashes_reports_fixed() {
	setup
	flags_x11
	echo 0 > "$T/crashes"
	run_check WAYLAND_DISPLAY=wayland-1
	check "no crash: exit 0" [ "$STATUS" -eq 0 ]
	check "no crash: works-again notification" notified "Chrome works on Wayland again"
	check "no crash: notification says which file to delete" notified "Delete $T/config/chrome-flags.conf"
	check "no crash: flags file kept, deleting it is the user's call" [ -f "$T/config/chrome-flags.conf" ]
	check "no crash: state holds the tested versions" [ "$(state)" = "$VERSIONS" ]
	check "no crash: throwaway profile removed" profile_gone
	check "no crash: its Chrome processes stopped" own_processes_gone
	teardown
}

test_pacman_failure_is_reported_and_retried() {
	setup
	flags_x11
	touch "$T/pacman-fails"
	run_check WAYLAND_DISPLAY=wayland-1
	check "pacman fails: exit non-zero" [ "$STATUS" -ne 0 ]
	check "pacman fails: critical urgency" notified "--urgency=critical|"
	check "pacman fails: failure title" notified "|Chrome Wayland check FAILED|"
	check "pacman fails: notification carries pacman's error" notified "package 'mesa' was not found"
	check "pacman fails: Chrome not started" chrome_not_started
	check "pacman fails: no state, so the next run retries" [ -z "$(state)" ]
	teardown
}

test_chrome_that_never_starts_is_reported_and_retried() {
	setup
	flags_x11
	touch "$T/chrome-never-ready"
	run_check WAYLAND_DISPLAY=wayland-1
	check "Chrome never ready: exit non-zero" [ "$STATUS" -ne 0 ]
	check "Chrome never ready: critical notification" notified "Chrome did not start on Wayland within 2s"
	check "Chrome never ready: no state, so the next run retries" [ -z "$(state)" ]
	check "Chrome never ready: throwaway profile removed" profile_gone
	check "Chrome never ready: its Chrome processes stopped" own_processes_gone
	teardown
}

test_no_wayland_session_waits_for_the_next_run() {
	setup
	flags_x11
	run_check
	check "no WAYLAND_DISPLAY: exit 0" [ "$STATUS" -eq 0 ]
	check "no WAYLAND_DISPLAY: Chrome not started" chrome_not_started
	check "no WAYLAND_DISPLAY: no notification" no_notification
	check "no WAYLAND_DISPLAY: no state, so the next run retries" [ -z "$(state)" ]
	teardown
}

test_no_flags_file_does_nothing
test_flags_file_without_x11_line_does_nothing
test_versions_already_tested_does_nothing
test_new_versions_and_crashes_reports_still_broken
test_new_versions_without_crashes_reports_fixed
test_pacman_failure_is_reported_and_retried
test_chrome_that_never_starts_is_reported_and_retried
test_no_wayland_session_waits_for_the_next_run

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
