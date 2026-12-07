#!/usr/bin/env bash
#
# Tests for fedora-update-cooldown.sh. Fake dnf, flatpak, pkgcli and sudo (tests/fakes) replace the real ones,
# so nothing on the system is touched and no network or password is needed.
# Usage: ./tests/run.sh

set -uo pipefail

TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
SCRIPT="${SCRIPT:-$TESTS_DIR/../fedora-update-cooldown.sh}"   # override to test another copy
REAL_PATH=$PATH

# ===========================================================================
# Helpers
# ===========================================================================

# Fresh sandbox per test: state folder, PackageKit files and the log of fake tool calls.
setup() {
  SANDBOX=$(mktemp -d)
  export SANDBOX
  unset DELAY_DAYS
  export XDG_STATE_HOME="$SANDBOX/state"
  export COOLDOWN_TEST_ROOT="$SANDBOX/root"
  mkdir -p "$COOLDOWN_TEST_ROOT/var/lib/PackageKit"
  # The same paths the script uses under COOLDOWN_TEST_ROOT; the fakes read them too.
  export PK_PREPARED="$COOLDOWN_TEST_ROOT/var/lib/PackageKit/prepared-update"
  export SYSTEM_UPDATE_LINK="$COOLDOWN_TEST_ROOT/system-update"
  export PATH="$TESTS_DIR/fakes:$REAL_PATH"
  STATE="$XDG_STATE_HOME/fedora-update-cooldown/seen.tsv"
  : > "$SANDBOX/calls.log"
}

# Runs the script without a terminal. Output goes to $SANDBOX/out; returns the script's exit code.
run() { "$SCRIPT" "$@" < /dev/null > "$SANDBOX/out" 2>&1; }

# Runs the script in a terminal (Python's pty module) and answers its question with $1.
run_answer() {
  local answer=$1; shift
  printf '%s\n' "$answer" | python3 -c '
import os, pty, sys
sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))' "$SCRIPT" "$@" > "$SANDBOX/out" 2>&1
}

# Pending system updates, one "name.arch evr repoid" per argument.
rpm_updates() { printf '%s\n' "$@" > "$SANDBOX/dnf-updates"; }

# Pending Flatpak updates of one remote: flatpak_updates INST REMOTE "app arch branch commit version"...
flatpak_updates() {
  local inst=$1 remote=$2 line; shift 2
  echo "$remote" >> "$SANDBOX/flatpak-$inst-origins"
  for line in "$@"; do tr ' ' '\t' <<< "$line"; done > "$SANDBOX/flatpak-$inst-$remote.tsv"
}

# Moves a state column (7 = first_seen, 8 = last_seen) back N days for keys matching a regex.
set_days_ago() {
  local key=$1 col=$2 days=$3 t
  t=$(( $(date +%s) - days * 86400 ))
  awk -F'\t' -v OFS='\t' -v k="$key" -v c="$col" -v t="$t" 'NR > 1 && $2 ~ k { $c = t } { print }' \
    "$STATE" > "$STATE.new" && mv "$STATE.new" "$STATE"
}

# Text of the "Ready to update" section of the last output.
ready_section() { sed -n '/Ready to update/,/^\s*$/p' "$SANDBOX/out"; }

# Assertions: each failed check is collected; a test passes when none failed.
expect()      { local msg=$1; shift; "$@" || failures+=("$msg"); }
out_has()     { grep -qF -- "$1" "$SANDBOX/out"; }
out_lacks()   { ! out_has "$1"; }
called()      { grep -qF -- "$1" "$SANDBOX/calls.log"; }
not_called()  { ! called "$1"; }

# ===========================================================================
# Tests
# ===========================================================================

test_clock() {
  rpm_updates "foo.x86_64 1.0-1.fc44 updates"
  run
  expect "new update is waiting 7 days" out_has "ready in 7 days"
  expect "waiting updates are only counted by default" out_lacks "foo"
  expect "the summary points to -v" out_has "Run with -v"
  run -v
  expect "-v lists each waiting update" out_has "foo"

  set_days_ago foo 7 8
  run
  expect "same version after 8 days is ready" grep -q foo <(ready_section)

  rpm_updates "foo.x86_64 1.1-1.fc44 updates"
  run
  expect "newer version restarts the clock" out_has "ready in 7 days"
  expect "newer version is not ready" out_lacks "Ready to update"
}

test_installs_exactly_what_waited() {
  rpm_updates "foo.x86_64 1.0-1.fc44 updates"
  flatpak_updates system flathub "org.test.App x86_64 stable abc123def456 2.0"
  run -s
  set_days_ago . 7 8
  printf '[update]\nprepared_ids=stale;0.1-1.fc44;x86_64;updates\n' > "$PK_PREPARED"

  run_answer y
  expect "PackageKit's metadata is refreshed even if recent" called "pkgcli refresh force"
  expect "PackageKit gets the exact package ID" called "pkgcli --yes update --download-only foo;1.0-1.fc44;x86_64;updates"
  expect "old prepared list is cleared first" bash -c "! grep -q stale '$PK_PREPARED'"
  expect "offline update is triggered" called "pkgcli offline-update trigger"
  expect "Flatpak gets the exact build, without runtime and extensions" \
    called "flatpak update -y --system --no-related --no-deps --commit=abc123def456ffff"
  expect "Flatpak is addressed by its full ref (app/arch/branch)" \
    grep -q 'flatpak update .* org.test.App/x86_64/stable$' "$SANDBOX/calls.log"
  expect "system Flatpak is updated as root" out_lacks "without root permissions"
}

test_restart_result_is_summarized() {
  local mark="$XDG_STATE_HOME/fedora-update-cooldown/offline-scheduled"
  local results="$COOLDOWN_TEST_ROOT/var/lib/PackageKit/offline-update-competed"
  mkdir -p "$(dirname "$mark")"

  echo "boot-before-restart" > "$mark"; touch -d '1 hour ago' "$mark"; touch "$results"
  run
  expect "the result is shown" out_has "completed successfully"
  expect "updated packages are counted" out_has "2 package(s) updated"
  expect "updated packages are not listed" out_lacks "Updated:"
  expect "the result is shown only once" test ! -e "$mark"

  echo "boot-before-restart" > "$mark"; touch -d '1 hour ago' "$results"
  run
  expect "restart without installing: says so" out_has "were not installed"
  expect "restart without installing: no old result shown" out_lacks "completed successfully"
}

test_waiting_dependency_is_flagged() {
  rpm_updates "foo.x86_64 1.0-1.fc44 updates" "bar.x86_64 2.0-1.fc44 updates"
  run -s
  set_days_ago foo 7 8
  set_days_ago bar 7 2
  echo " bar   x86_64 0:2.0-1.fc44 updates   1.0 MiB" > "$SANDBOX/dnf-deps"

  run
  expect "a waiting update pulled in as a dependency is pointed out" out_has "would be installed now as a dependency"
  expect "the note names it" bash -c "sed -n '/as a dependency/,\$p' '$SANDBOX/out' | grep -q bar"
}

test_refuses_different_prepared_version() {
  rpm_updates "foo.x86_64 1.0-1.fc44 updates"
  run -s
  set_days_ago . 7 8
  touch "$SANDBOX/pk-newer"

  run_answer y
  expect "the update is cancelled" called "pkgcli offline-update cancel"
  expect "the prepared list is removed" test ! -e "$PK_PREPARED"
  expect "nothing is triggered" not_called "pkgcli offline-update trigger"
  expect "the user is told" out_has "cancelled"
}

test_needs_a_clear_yes() {
  rpm_updates "foo.x86_64 1.0-1.fc44 updates"
  flatpak_updates system flathub "org.test.App x86_64 stable abc123def456 2.0"
  run -s
  set_days_ago . 7 8

  run
  expect "without a terminal it says nothing was installed" out_has "nothing was installed"
  run_answer n
  expect "no Flatpak update without a yes" not_called "flatpak update"
  expect "no system update without a yes" not_called "pkgcli"
}

test_offline_changes_nothing() {
  rpm_updates "foo.x86_64 1.0-1.fc44 updates"
  run -s
  set_days_ago foo 7 3
  cp "$STATE" "$SANDBOX/state-before"
  touch "$SANDBOX/dnf-fail"

  run; local code=$?
  expect "exits with an error" test "$code" -eq 1
  expect "state file is unchanged" cmp -s "$STATE" "$SANDBOX/state-before"
}

test_missing_repo_keeps_dates() {
  rpm_updates "foo.x86_64 1.0-1.fc44 updates" "bar.x86_64 2.0-1.fc44 updates"
  run -s
  set_days_ago . 7 8

  rpm_updates "foo.x86_64 1.0-1.fc44 updates"
  run -s
  rpm_updates "foo.x86_64 1.0-1.fc44 updates" "bar.x86_64 2.0-1.fc44 updates"
  run
  expect "update that came back keeps its date" grep -q bar <(ready_section)

  rpm_updates "foo.x86_64 1.0-1.fc44 updates"
  set_days_ago bar 8 20
  run -s
  expect "update missing for 20 days is forgotten" bash -c "! grep -q '^rpm.bar' '$STATE'"

  mv "$XDG_STATE_HOME/fedora-update-cooldown" "$XDG_STATE_HOME/delayed-update"
  run
  expect "state from the old project name (delayed-update) is moved, dates kept" grep -q foo <(ready_section)
}

test_unreadable_flatpak_remote() {
  rpm_updates "foo.x86_64 1.0-1.fc44 updates"
  flatpak_updates system flathub "org.test.App x86_64 stable abc123def456 2.0"
  flatpak_updates system fedora "org.fedora.Thing x86_64 stable 999999999999 1.0"
  touch "$SANDBOX/flatpak-fail-fedora"

  run -s; local code=$?
  expect "run succeeds" test "$code" -eq 0
  expect "the failing remote is reported" out_has 'could not check remote "fedora"'
  expect "other Flatpak updates are recorded" grep -q org.test.App "$STATE"
  expect "system updates are recorded" grep -q foo "$STATE"
}

test_system_updates_held_flatpaks_still_update() {
  rpm_updates "foo.x86_64 1.0-1.fc44 updates"
  flatpak_updates system flathub "org.test.App x86_64 stable abc123def456 2.0"
  run -s
  set_days_ago . 7 8

  touch "$SYSTEM_UPDATE_LINK"
  run_answer y
  expect "already scheduled: system updates are held with a message" out_has "already scheduled"
  expect "already scheduled: Flatpaks are still updated" called "flatpak update"

  rm "$SYSTEM_UPDATE_LINK"; : > "$SANDBOX/calls.log"
  touch "$COOLDOWN_TEST_ROOT/var/lib/PackageKit/prepared-upgrade"
  run_answer y
  expect "release upgrade downloaded: system updates are held with a message" out_has "release upgrade is downloaded"
  expect "release upgrade downloaded: Flatpaks are still updated" called "flatpak update"

  expect "no system update is prepared or triggered in either case" not_called "pkgcli"
}

# ===========================================================================
# Runner
# ===========================================================================

passed=0 failed=0

if bash -n "$SCRIPT"; then echo "ok    syntax"; passed=$((passed + 1)); else echo "FAIL  syntax"; failed=$((failed + 1)); fi

if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck "$SCRIPT"; then echo "ok    shellcheck"; passed=$((passed + 1)); else echo "FAIL  shellcheck"; failed=$((failed + 1)); fi
else
  echo "skip  shellcheck (not installed)"
fi

for t in $(declare -F | awk '$3 ~ /^test_/ { print $3 }'); do
  setup
  failures=()
  "$t"
  if (( ${#failures[@]} )); then
    echo "FAIL  ${t#test_}"
    printf '        - %s\n' "${failures[@]}"
    echo "        last output:"; sed 's/^/        | /' "$SANDBOX/out" | tail -15
    failed=$((failed + 1))
  else
    echo "ok    ${t#test_}"
    passed=$((passed + 1))
  fi
  rm -rf "$SANDBOX"
done

echo
echo "$passed passed, $failed failed"
(( failed == 0 ))
