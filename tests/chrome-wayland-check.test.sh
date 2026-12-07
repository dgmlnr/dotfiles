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
[ -e "$STUB_DIR/notify-fails" ] && exit 1
printf '%s|' "$@" >> "$STUB_DIR/notifications"
echo >> "$STUB_DIR/notifications"
SH
	# Like Chrome: links SingletonLock into the profile once it is up, logs GPU
	# process crashes on stderr, and leaves a child process that carries the profile
	# path. Flag files in $STUB_DIR make it exit early or die during the test.
	cat > "$T/bin/fake-chrome" <<'SH'
#!/bin/sh
echo "$*" >> "$STUB_DIR/chrome-calls"
[ -e "$STUB_DIR/chrome-exits-early" ] && exit 1
for a in "$@"; do case $a in --user-data-dir=*) dir=${a#--user-data-dir=} ;; esac; done
bash -c 'exec -a "$0" sleep 300' "fake-gpu-process --user-data-dir=$dir" > /dev/null 2>&1 &
[ -e "$STUB_DIR/chrome-never-ready" ] || ln -s "fakehost-$$" "$dir/SingletonLock"
i=0
while [ "$i" -lt "$(cat "$STUB_DIR/crashes" 2> /dev/null || echo 0)" ]; do
	echo "[1:1:1207/1.1:ERROR:content/browser/gpu/gpu_process_host.cc:1042] GPU process exited unexpectedly: exit_code=132" >&2
	i=$((i + 1))
done
[ -e "$STUB_DIR/chrome-dies" ] && exit 0
while :; do sleep 1; done
SH
	chmod +x "$T/bin/"*
	# A process of another Chrome profile, which the check must leave alone. One
	# process (exec -a), so killing its PID leaves no orphan holding the output open.
	bash -c 'exec -a "$0" sleep 300' "decoy --user-data-dir=$T/decoy-profile" > /dev/null 2>&1 &
	DECOY=$!
}

teardown() {
	kill "$DECOY" 2> /dev/null
	pkill -f -- "--user-data-dir=$T/" 2> /dev/null
	rm -rf -- "$T"
}

flags_x11() { printf '# workaround\n--ozone-platform=x11\n' > "$T/config/chrome-flags.conf"; }
tested_before() { # versions, result
	mkdir -p "$T/state/chrome-wayland-check"
	printf '%s\n' "$1" > "$T/state/chrome-wayland-check/tested"
	printf '%s\n' "$2" > "$T/state/chrome-wayland-check/result"
}

run_check() { # extra env assignments...
	env -i PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" STUB_DIR="$T" \
		XDG_CONFIG_HOME="$T/config" XDG_STATE_HOME="$T/state" XDG_RUNTIME_DIR="$T/run" \
		DBUS_SESSION_BUS_ADDRESS=unix:path=/dev/null \
		CHROME_WAYLAND_CHECK_CHROME="$T/bin/fake-chrome" CHROME_WAYLAND_CHECK_SECONDS=1 \
		CHROME_WAYLAND_CHECK_START_TIMEOUT=2 "$@" sh "$SCRIPT" > "$T/out" 2>&1
	STATUS=$?
}

state() { cat "$T/state/chrome-wayland-check/tested" 2> /dev/null; }
result() { cat "$T/state/chrome-wayland-check/result" 2> /dev/null; }
notified() { grep -qF -- "$1" "$T/notifications" 2> /dev/null; }
no_notification() { [ ! -s "$T/notifications" ]; }
printed() { grep -qF -- "$1" "$T/out"; }
chrome_started() { [ -e "$T/chrome-calls" ]; }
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
	check "flags without the x11 flag: exit 0" [ "$STATUS" -eq 0 ]
	check "flags without the x11 flag: Chrome not started" chrome_not_started
	check "flags without the x11 flag: no notification" no_notification
	teardown
}

test_x11_flag_sharing_a_line_with_blanks_and_cr_is_found() {
	setup
	printf -- '--password-store=basic  --ozone-platform=x11 \r\n' > "$T/config/chrome-flags.conf"
	run_check WAYLAND_DISPLAY=wayland-1
	check "x11 flag on a shared line with a CR: Chrome started" chrome_started
	teardown
}

test_longer_flag_with_the_x11_prefix_does_not_count() {
	setup
	printf -- '--ozone-platform=x11foo\n' > "$T/config/chrome-flags.conf"
	run_check WAYLAND_DISPLAY=wayland-1
	check "longer flag with the x11 prefix: Chrome not started" chrome_not_started
	teardown
}

test_versions_already_tested_and_crashing_does_nothing() {
	setup
	flags_x11
	tested_before "$VERSIONS" crashes
	run_check WAYLAND_DISPLAY=wayland-1
	check "same versions, crashed: exit 0" [ "$STATUS" -eq 0 ]
	check "same versions, crashed: Chrome not started" chrome_not_started
	check "same versions, crashed: no notification" no_notification
	teardown
}

test_versions_already_tested_and_working_reminds_again() {
	setup
	flags_x11
	tested_before "$VERSIONS" works
	run_check WAYLAND_DISPLAY=wayland-1
	check "same versions, worked: exit 0" [ "$STATUS" -eq 0 ]
	check "same versions, worked: Chrome not started" chrome_not_started
	check "same versions, worked: works-again notification repeats" notified "Chrome works on Wayland again"
	check "same versions, worked: reminder in the journal" printed "already tested: works on Wayland"
	teardown
}

test_new_versions_and_crashes_reports_still_broken() {
	setup
	flags_x11
	tested_before $'google-chrome 152.0.7977.64-1\nmesa 1:26.2.1-1' crashes
	echo 3 > "$T/crashes"
	run_check WAYLAND_DISPLAY=wayland-1
	check "crashes: exit 0" [ "$STATUS" -eq 0 ]
	check "crashes: Chrome started on Wayland" grep -qF -- '--ozone-platform=wayland' "$T/chrome-calls"
	check "crashes: Chrome started with a throwaway profile" grep -qF -- "--user-data-dir=$T/run/chrome-wayland-check." "$T/chrome-calls"
	check "crashes: no remote debugging port" bash -c "! grep -qF -- '--remote-debugging' '$T/chrome-calls'"
	check "crashes: still-broken notification" notified "Chrome still crashes on Wayland"
	check "crashes: notification names both versions and the count" \
		notified "Chrome 158.0.8127.88-1, Mesa 1:26.3.1-3: the GPU process crashed 3 time(s)"
	check "crashes: verdict in the journal" printed "the GPU process crashed 3 time(s) in 1s on Wayland"
	check "crashes: state holds the tested versions" [ "$(state)" = "$VERSIONS" ]
	check "crashes: result recorded" [ "$(result)" = crashes ]
	check "crashes: flags file kept" grep -qx -- '--ozone-platform=x11' "$T/config/chrome-flags.conf"
	check "crashes: throwaway profile and log removed" profile_gone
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
	check "no crash: verdict in the journal" printed "no GPU process crash in 1s on Wayland"
	check "no crash: flags file kept, deleting it is the user's call" [ -f "$T/config/chrome-flags.conf" ]
	check "no crash: state holds the tested versions" [ "$(state)" = "$VERSIONS" ]
	check "no crash: result recorded" [ "$(result)" = works ]
	check "no crash: throwaway profile and log removed" profile_gone
	check "no crash: its Chrome processes stopped" own_processes_gone
	teardown
}

test_chrome_dying_during_the_test_is_not_a_pass() {
	setup
	flags_x11
	touch "$T/chrome-dies"
	run_check WAYLAND_DISPLAY=wayland-1
	check "Chrome dies: exit non-zero" [ "$STATUS" -ne 0 ]
	check "Chrome dies: failure notification" notified "Chrome exited during the 1s test on Wayland"
	check "Chrome dies: no works-again notification" bash -c "! grep -qF 'works on Wayland again' '$T/notifications'"
	check "Chrome dies: no state, so the next run retries" [ -z "$(state)" ]
	check "Chrome dies: its Chrome processes stopped" own_processes_gone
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

test_chrome_that_exits_at_once_is_reported_and_retried() {
	setup
	flags_x11
	touch "$T/chrome-exits-early"
	run_check WAYLAND_DISPLAY=wayland-1
	check "Chrome exits at once: exit non-zero" [ "$STATUS" -ne 0 ]
	check "Chrome exits at once: failure notification" notified "Chrome exited before it started on Wayland"
	check "Chrome exits at once: no state, so the next run retries" [ -z "$(state)" ]
	check "Chrome exits at once: throwaway profile and log removed" profile_gone
	teardown
}

test_chrome_that_never_starts_is_reported_and_retried() {
	setup
	flags_x11
	touch "$T/chrome-never-ready"
	run_check WAYLAND_DISPLAY=wayland-1
	check "Chrome never ready: exit non-zero" [ "$STATUS" -ne 0 ]
	check "Chrome never ready: failure notification" notified "Chrome did not start on Wayland within 2s"
	check "Chrome never ready: no state, so the next run retries" [ -z "$(state)" ]
	check "Chrome never ready: throwaway profile and log removed" profile_gone
	check "Chrome never ready: its Chrome processes stopped" own_processes_gone
	teardown
}

test_failing_notify_send_leaves_no_state() {
	setup
	flags_x11
	echo 3 > "$T/crashes"
	touch "$T/notify-fails"
	run_check WAYLAND_DISPLAY=wayland-1
	check "notify-send fails: exit non-zero" [ "$STATUS" -ne 0 ]
	check "notify-send fails: no state, so the next run retries" [ -z "$(state)" ]
	check "notify-send fails: its Chrome processes stopped" own_processes_gone
	teardown
}

test_no_wayland_session_waits_then_reports() {
	setup
	flags_x11
	run_check
	check "no WAYLAND_DISPLAY, run 1: exit 0" [ "$STATUS" -eq 0 ]
	check "no WAYLAND_DISPLAY, run 1: Chrome not started" chrome_not_started
	check "no WAYLAND_DISPLAY, run 1: no notification" no_notification
	check "no WAYLAND_DISPLAY, run 1: no state, so the next run retries" [ -z "$(state)" ]
	run_check
	check "no WAYLAND_DISPLAY, run 2: still quiet" no_notification
	run_check
	check "no WAYLAND_DISPLAY, run 3: exit non-zero" [ "$STATUS" -ne 0 ]
	check "no WAYLAND_DISPLAY, run 3: critical notification" notified "No WAYLAND_DISPLAY in the systemd user environment for 3 runs in a row"
	check "no WAYLAND_DISPLAY, run 3: Chrome not started" chrome_not_started
	run_check
	check "no WAYLAND_DISPLAY, run 4: the failure repeats" [ "$(grep -c 'No WAYLAND_DISPLAY' "$T/notifications")" -eq 2 ]
	echo 3 > "$T/crashes"
	run_check WAYLAND_DISPLAY=wayland-1
	check "WAYLAND_DISPLAY back: the test runs" chrome_started
	check "WAYLAND_DISPLAY back: skip count cleared" [ ! -e "$T/state/chrome-wayland-check/skips" ]
	teardown
}

test_unreadable_skip_count_starts_over() {
	setup
	flags_x11
	mkdir -p "$T/state/chrome-wayland-check"
	echo garbage > "$T/state/chrome-wayland-check/skips"
	run_check
	check "garbage skip count: exit 0" [ "$STATUS" -eq 0 ]
	check "garbage skip count: no notification" no_notification
	check "garbage skip count: counted as the first skip" [ "$(cat "$T/state/chrome-wayland-check/skips")" = 1 ]
	teardown
}

test_failing_mktemp_is_reported_and_kills_nothing() {
	setup
	flags_x11
	run_check WAYLAND_DISPLAY=wayland-1 XDG_RUNTIME_DIR="$T/missing"
	check "mktemp fails: exit non-zero" [ "$STATUS" -ne 0 ]
	check "mktemp fails: failure notification" notified "Could not create a throwaway Chrome profile in $T/missing"
	check "mktemp fails: Chrome not started" chrome_not_started
	check "mktemp fails: no state, so the next run retries" [ -z "$(state)" ]
	check "mktemp fails: another profile's process untouched" decoy_alive
	teardown
}

test_no_flags_file_does_nothing
test_flags_file_without_x11_line_does_nothing
test_x11_flag_sharing_a_line_with_blanks_and_cr_is_found
test_longer_flag_with_the_x11_prefix_does_not_count
test_unreadable_skip_count_starts_over
test_failing_mktemp_is_reported_and_kills_nothing
test_versions_already_tested_and_crashing_does_nothing
test_versions_already_tested_and_working_reminds_again
test_new_versions_and_crashes_reports_still_broken
test_new_versions_without_crashes_reports_fixed
test_chrome_dying_during_the_test_is_not_a_pass
test_pacman_failure_is_reported_and_retried
test_chrome_that_exits_at_once_is_reported_and_retried
test_chrome_that_never_starts_is_reported_and_retried
test_failing_notify_send_leaves_no_state
test_no_wayland_session_waits_then_reports

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
