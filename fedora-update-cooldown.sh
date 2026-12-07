#!/usr/bin/env bash
#
# fedora-update-cooldown.sh - only offers updates that stayed pending at the exact same version for DELAY_DAYS days (default 7).
# Covers dnf (system packages) and Flatpak (system + user installs).
#
# System packages are downloaded now and installed on the next restart or shut down
# (choose your desktop's "install updates" option). Flatpaks are updated right away.
#
# Usage:
#   ./fedora-update-cooldown.sh           check, list the ready updates, ask Y/n
#   ./fedora-update-cooldown.sh -d 10     use a 10-day delay instead of 7 (or set DELAY_DAYS=10)
#   ./fedora-update-cooldown.sh -s        only record what is pending, then exit
#   ./fedora-update-cooldown.sh -v        also list each update that is still waiting (default: a count per source)
#
# State is kept in ~/.local/state/fedora-update-cooldown/

# ===========================================================================
# Settings
# ===========================================================================

# Treat unset variables and failures inside pipelines as errors.
set -uo pipefail

# Days an update must stay at the same version before it is offered (-d or the DELAY_DAYS variable override it).
DELAY_DAYS="${DELAY_DAYS:-7}"

# Days an update that disappeared from the list keeps its date, in case it comes back.
GRACE_DAYS=14

# Folder holding the state file, the lock and the "scheduled" mark.
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/fedora-update-cooldown"

# Record of pending updates and when each was first seen.
# One line per update, with a header line. An update is identified by source + key + version_id.
#   source         rpm | flatpak-system | flatpak-user
#   key            "name.arch" (rpm) or "app/arch/branch" (Flatpak)
#   version_id     epoch:version-release (rpm) or commit (Flatpak)
#   target         PackageKit package ID (rpm) or "remote app/arch/branch" (Flatpak)
#   label          name shown on screen
#   version_label  version shown on screen
#   first_seen     epoch seconds when this exact version was first seen
#   last_seen      epoch seconds when it was last seen pending
STATE_FILE="$STATE_DIR/seen.tsv"

# Column names written as the first line of the state file.
STATE_HEADER=$'source\tkey\tversion_id\ttarget\tlabel\tversion_label\tfirst_seen\tlast_seen'

# Holds the boot ID of the boot that scheduled system updates, to report the result after the restart.
OFFLINE_MARK="$STATE_DIR/offline-scheduled"

# Empty normally. The tests point it at a temporary folder, so the system paths below aren't touched.
TEST_ROOT="${COOLDOWN_TEST_ROOT:-}"

# Exists while system updates are waiting for the next restart.
SYSTEM_UPDATE_LINK="$TEST_ROOT/system-update"

# PackageKit's list of downloaded updates, used to check it prepared the versions that waited.
PK_PREPARED="$TEST_ROOT/var/lib/PackageKit/prepared-update"

# Exists when a Fedora release upgrade was downloaded (by GNOME Software or Discover) and not installed yet.
PK_PREPARED_UPGRADE="$TEST_ROOT/var/lib/PackageKit/prepared-upgrade"

# PackageKit's result of the last restart-time update (the misspelling is PackageKit's own).
PK_RESULTS="$TEST_ROOT/var/lib/PackageKit/offline-update-competed"

# Set to 1 by -s: only record pending updates, don't offer anything.
SCAN_ONLY=0

# Set to 1 by -v: list each waiting update instead of a count per source.
VERBOSE=0

# ===========================================================================
# Options and checks
# ===========================================================================

usage() { awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "$0"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    -d|--days)      shift; DELAY_DAYS="${1:-}"; shift || true ;;
    -s|--scan-only) SCAN_ONLY=1; shift ;;
    -v|--verbose)   VERBOSE=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ "$DELAY_DAYS" =~ ^[0-9]{1,4}$ ]] || { echo "The delay must be a whole number of days (0-9999)." >&2; exit 2; }
DELAY_DAYS=$((10#$DELAY_DAYS))

# As root the state, and the Flatpak user install, would be root's instead of yours.
if [[ $EUID -eq 0 ]]; then
  echo "Run this as your normal user, not as root (sudo, su). It asks for your password when it needs it." >&2
  exit 2
fi

if [[ -t 1 ]]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; D=$'\e[2m'; R=$'\e[0m'; else B= G= Y= D= R=; fi

# ===========================================================================
# Collecting pending updates
# ===========================================================================
# Each collector prints one line per pending update:
#   source  key  version_id  target  label  version_label

# System packages. Runs without sudo, so "-s" can run unattended.
# A third-party repository that can't be reached is skipped; its updates keep their dates (grace period).
# Fails (and the run stops without touching the state) if Fedora's own repositories can't be reached.
collect_rpm() {
  command -v dnf >/dev/null 2>&1 || return 0
  local out na evr repo name arch label

  if ! out=$(dnf repoquery --refresh -q --setopt=skip_if_unavailable=True --upgrades --latest-limit=1 \
               --queryformat '%{name}.%{arch} %{evr} %{repoid}\n'); then
    echo "dnf: could not get the list of pending updates (offline?). Nothing was changed." >&2
    return 1
  fi

  while read -r na evr repo; do
    [[ -n "${na:-}" && -n "${evr:-}" && -n "${repo:-}" ]] || continue
    repo=${repo%\\n}
    name=${na%.*}
    arch=${na##*.}
    label=$name; [[ "$arch" == i686 ]] && label="$name.i686"
    printf 'rpm\t%s\t%s\t%s\t%s\t%s\n' "$na" "$evr" "$name;$evr;$arch;$repo" "$label" "$evr"
  done <<< "$out"
}

# Flatpak, system and user installations. Only remotes that have something installed are queried,
# one at a time: a remote that can't be read (offline, or not readable without root) is skipped with a warning.
collect_flatpak() {
  command -v flatpak >/dev/null 2>&1 || return 0
  local inst remote out

  for inst in system user; do
    while read -r remote; do
      [[ -n "$remote" ]] || continue
      if ! out=$(flatpak remote-ls --"$inst" --updates "$remote" \
                   --columns=application,arch,branch,commit,version 2>/dev/null </dev/null); then
        echo "flatpak ($inst): could not check remote \"$remote\", skipped this time." >&2
        continue
      fi
      # Key is the full ref "app/arch/branch", target is "remote app/arch/branch".
      # The (short) commit is the version ID: it changes with every build.
      awk -F'\t' -v OFS='\t' -v src="flatpak-$inst" -v remote="$remote" '
        $1 != "" && $4 != "" {
          ref   = $1 "/" $2 "/" $3
          label = ($3 == "stable") ? $1 : $1 "//" $3
          ver   = ($5 != "") ? $5 : "commit " substr($4, 1, 12)
          print src, ref, $4, remote " " ref, label, ver
        }' <<< "$out"
    done < <(flatpak list --"$inst" --columns=origin 2>/dev/null | sort -u)
  done
}

# ===========================================================================
# PackageKit (schedules system updates for the next restart)
# ===========================================================================
# Recent PackageKit ships "pkgcli", older versions "pkcon". Both accept exact package IDs,
# so only the version that waited is downloaded, never a newer one.

if   command -v pkgcli >/dev/null 2>&1; then PK=pkgcli
elif command -v pkcon  >/dev/null 2>&1; then PK=pkcon
else PK=""
fi

pk_refresh() {
  if [[ $PK == pkgcli ]]; then sudo pkgcli refresh force
  else                         sudo pkcon refresh force; fi
}

pk_download() {
  if [[ $PK == pkgcli ]]; then sudo pkgcli --yes update --download-only "$@"
  else                         sudo pkcon -y --only-download update "$@"; fi
}

pk_trigger() {
  if [[ $PK == pkgcli ]]; then sudo pkgcli offline-update trigger
  else                         sudo pkcon offline-trigger; fi
}

pk_cancel() {
  if [[ $PK == pkgcli ]]; then sudo pkgcli offline-update cancel
  else                         sudo pkcon offline-cancel; fi
}

# Deletes PackageKit's list of downloaded updates, so an old or refused list can't be installed
# from the desktop's restart / shut down menu.
pk_clear_prepared() { sudo rm -f "$PK_PREPARED"; }

pk_status() {
  if [[ $PK == pkgcli ]]; then pkgcli offline-update status
  else                         pkcon offline-status; fi
}

# Safety net: fails if PackageKit's list of downloaded updates can't be read,
# or holds a different version of a package we asked for.
# Requested packages missing from the list only get a warning: they are offered again next run.
# Arguments: the package IDs that were requested.
pk_prepared_matches() {
  local -A want_id=() want_name=() got=()
  local id ids
  for id in "$@"; do want_id[$id]=1; want_name[${id%%;*}]=1; done
  if ! ids=$({ cat "$PK_PREPARED" 2>/dev/null || sudo cat "$PK_PREPARED" 2>/dev/null; } | sed -n 's/^prepared_ids=//p') \
     || [[ -z "$ids" ]]; then
    echo "Could not read PackageKit's list of downloaded updates ($PK_PREPARED)." >&2
    return 1
  fi
  while read -r id; do
    [[ -n "$id" ]] || continue
    got[$id]=1
    if [[ -n "${want_name[${id%%;*}]:-}" && -z "${want_id[$id]:-}" ]]; then
      echo "PackageKit prepared $id, which is not the version that waited." >&2
      return 1
    fi
  done < <(tr ',' '\n' <<< "$ids")
  for id in "$@"; do
    [[ -n "${got[$id]:-}" ]] || echo "${Y}Not prepared by PackageKit: $id. It will be offered again next run.${R}"
  done
}

# ===========================================================================
# Helpers
# ===========================================================================

boot_id() { cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown; }

offline_scheduled() { [[ -e "$SYSTEM_UPDATE_LINK" ]]; }

upgrade_downloaded() { [[ -e "$PK_PREPARED_UPGRADE" ]]; }

ago() {
  local d=$(( $1 / 86400 ))
  case $d in 0) echo "today" ;; 1) echo "1 day ago" ;; *) echo "$d days ago" ;; esac
}

days() { if (( $1 == 1 )); then echo "1 day"; else echo "$1 days"; fi; }

# Days until an update seen $1 seconds ago is ready.
days_left() { echo $(( (threshold - $1 + 86399) / 86400 )); }

section_name() {
  case $1 in
    rpm)            echo "System packages (dnf)" ;;
    flatpak-system) echo "Flatpak (system)" ;;
    flatpak-user)   echo "Flatpak (user)" ;;
  esac
}

# Prints updates grouped by source. $1 = "ready" or "waiting" (adds days left);
# the other arguments are "source<TAB>label<TAB>version<TAB>age_in_seconds".
# Columns are as wide as the longest name and version ($label_w, $ver_w).
print_list() {
  local mode=$1; shift
  local last="" line src label verlabel age extra
  for line in "$@"; do
    IFS=$'\t' read -r src label verlabel age <<< "$line"
    if [[ "$src" != "$last" ]]; then
      echo "  ${B}$(section_name "$src")${R}"; last=$src
    fi
    extra=""
    [[ $mode == waiting ]] && extra="  ${D}(ready in $(days "$(days_left "$age")"))${R}"
    printf '    %-*s  %-*s  First seen: %s%s\n' "$label_w" "$label" "$ver_w" "$verlabel" "$(ago "$age")" "$extra"
  done
}

# Prints one line per source: how many updates wait, and when the first of them is ready.
# Same arguments as print_list (rows are sorted by source, oldest first).
print_summary() {
  local line src label verlabel age last="" i
  local -A count=()
  local order=() next=()
  for line in "$@"; do
    IFS=$'\t' read -r src label verlabel age <<< "$line"
    if [[ "$src" != "$last" ]]; then order+=("$src"); next+=("$(days_left "$age")"); last=$src; fi
    count[$src]=$(( ${count[$src]:-0} + 1 ))
  done
  for i in "${!order[@]}"; do
    printf '  %-24s %4d   %s\n' "$(section_name "${order[$i]}")" "${count[${order[$i]}]}" \
      "${D}first one ready in $(days "${next[$i]}")${R}"
  done
}

# ===========================================================================
# Main
# ===========================================================================

# One-time move of the state folder from the project's old name (delayed-update), so dates are kept.
OLD_STATE_DIR="$(dirname "$STATE_DIR")/delayed-update"
if [[ -d "$OLD_STATE_DIR" && ! -e "$STATE_DIR" ]]; then
  mv "$OLD_STATE_DIR" "$STATE_DIR"
fi

if ! { mkdir -p "$STATE_DIR" && touch "$STATE_FILE" && exec 9> "$STATE_DIR/lock"; } 2>/dev/null; then
  echo "Can't write to $STATE_DIR (owned by root after a sudo run?)." >&2
  exit 1
fi

# One run at a time (e.g. the login timer and a manual run). A -s run just leaves it to the other run.
if ! flock -n 9; then
  if (( SCAN_ONLY )); then echo "Another run is in progress and records the updates itself."; exit 0; fi
  echo "Another run of fedora-update-cooldown is in progress. Try again in a minute." >&2
  exit 1
fi

now=$(date +%s)
threshold=$(( DELAY_DAYS * 86400 ))
grace=$(( GRACE_DAYS * 86400 ))

# --- Scheduled in this boot but no longer pending: it was cancelled, forget it --
if [[ -f "$OFFLINE_MARK" && "$(cat "$OFFLINE_MARK")" == "$(boot_id)" ]] && ! offline_scheduled; then
  rm -f "$OFFLINE_MARK"
fi

# --- First interactive run after the scheduled restart: show its result ------
# Shown once. The list of updated packages is replaced by a count (it was shown before the restart),
# unless -v is given. A result older than the mark belongs to an earlier update: this one wasn't installed.
if (( ! SCAN_ONLY )) && [[ -f "$OFFLINE_MARK" && "$(cat "$OFFLINE_MARK")" != "$(boot_id)" ]] && ! offline_scheduled; then
  installed=0; [[ "$PK_RESULTS" -nt "$OFFLINE_MARK" ]] && installed=1
  rm -f "$OFFLINE_MARK"
  if (( ! installed )); then
    echo "${Y}The updates scheduled before the last restart were not installed${R} (restarted without the install option?)."
    echo "They are offered again below."
    echo
  elif [[ -n $PK ]]; then
    echo "${D}Result of the last restart-time update:${R}"
    result=$(pk_status 2>&1)
    if (( VERBOSE )); then
      echo "$result"
    else
      grep -v -e 'Updated:' -e 'not triggered' -e 'No offline update is prepared' -e '^[[:space:]]*$' <<< "$result"
      updated=$(grep -c 'Updated:' <<< "$result")
      if (( updated )); then
        if [[ $PK == pkgcli ]]; then cmd="pkgcli offline-update status"; else cmd="pkcon offline-status"; fi
        echo "  $updated package(s) updated. ${D}To list them: $cmd${R}"
      fi
    fi
    echo
  fi
fi

# --- Collect ----------------------------------------------------------------
echo "Checking for pending updates..."
pending_rpm=$(collect_rpm) || exit 1
pending_fp=$(collect_flatpak)
pending=$(printf '%s\n%s\n' "$pending_rpm" "$pending_fp")

# --- Merge with the state file -----------------------------------------------
# Pending now: keep first_seen if the same version is known, else start the clock now; last_seen = now.
# Known but not pending now: kept (hidden) for GRACE_DAYS after last seen, so a repository that is
# briefly unreachable doesn't reset its clocks. Rows from older state files (no last_seen) count as seen just before this run.
# A first_seen in the future (the clock was wrong) or not a number (damaged file) is reset to now.
# An extra 9th column (1 = pending now, 0 = kept) is used below and not saved.
# Sorted by source (rpm first), then oldest first, then name.
merged=$(awk -F'\t' -v OFS='\t' -v now="$now" -v grace="$grace" '
  FILENAME == ARGV[1] {
    if ($1 == "source" || NF < 7) next
    id = $1 SUBSEP $2 SUBSEP $3
    first[id] = ($7 ~ /^[0-9]+$/ && $7 + 0 <= now + 0) ? $7 : now
    last[id]  = ($8 ~ /^[0-9]+$/) ? $8 : now - 1
    row[id]   = $1 OFS $2 OFS $3 OFS $4 OFS $5 OFS $6
    next
  }
  NF >= 6 {
    id = $1 SUBSEP $2 SUBSEP $3
    if (id in cur) next
    cur[id] = 1
    print $1, $2, $3, $4, $5, $6, ((id in first) ? first[id] : now), now, 1
  }
  END {
    for (id in row)
      if (!(id in cur) && now - last[id] < grace) print row[id], first[id], last[id], 0
  }' "$STATE_FILE" - <<< "$pending" | sort -t$'\t' -k1,1r -k7,7n -k5,5)

tmp=$(mktemp "$STATE_DIR/seen.XXXXXX")
{
  printf '%s\n' "$STATE_HEADER"
  if [[ -n "$merged" ]]; then cut -f1-8 <<< "$merged"; fi
} > "$tmp" && mv "$tmp" "$STATE_FILE" || {
  rm -f "$tmp"
  echo "Could not save $STATE_FILE (disk full?). The previous record was kept." >&2
  exit 1
}

# --- System updates possible this run? ---------------------------------------
rpm_blocked=""
if offline_scheduled; then
  rpm_blocked="System updates are already scheduled for the next restart. Restart with your desktop's \"install updates\" option first."
elif upgrade_downloaded; then
  rpm_blocked="A Fedora release upgrade is downloaded but not installed. Install it or cancel it in your software center first."
elif [[ -z $PK ]]; then
  rpm_blocked="PackageKit's command-line tool (pkgcli or pkcon) was not found. Install it with: sudo dnf install PackageKit"
fi

# --- Split into ready / waiting ------------------------------------------------
ready=(); waiting=()
rpm_ids=(); rpm_nevras=()
fp_system_targets=(); fp_system_commits=()
fp_user_targets=();   fp_user_commits=()
rpm_held=0
declare -A waiting_rpm=()   # "name.arch" -> "evr<TAB>age" of system updates still waiting

while IFS=$'\t' read -r src key ver target label verlabel first _last current; do
  [[ -n "${src:-}" && "$current" == 1 ]] || continue   # only what is pending right now
  age=$(( now - first ))
  row="$src"$'\t'"$label"$'\t'"$verlabel"$'\t'"$age"
  if (( age < threshold )); then
    waiting+=("$row")
    [[ $src == rpm ]] && waiting_rpm[$key]="$ver"$'\t'"$age"
    continue
  fi
  case $src in
    rpm)
      if [[ -n $rpm_blocked ]]; then rpm_held=$(( rpm_held + 1 )); continue; fi
      rpm_ids+=("$target")
      rpm_nevras+=("${key%.*}-$ver.${key##*.}")
      ;;
    flatpak-system) fp_system_targets+=("$target"); fp_system_commits+=("$ver") ;;
    flatpak-user)   fp_user_targets+=("$target");   fp_user_commits+=("$ver") ;;
  esac
  ready+=("$row")
done <<< "$merged"

total=$(( ${#ready[@]} + ${#waiting[@]} + rpm_held ))
echo

if (( SCAN_ONLY )); then
  echo "Recorded $total pending update(s): $(( ${#ready[@]} + rpm_held )) ready, ${#waiting[@]} still waiting."
  exit 0
fi

if (( total == 0 )); then
  echo "${G}Everything is up to date.${R}"
  exit 0
fi

# Column widths for print_list.
label_w=20 ver_w=12
for line in "${ready[@]}" "${waiting[@]}"; do
  IFS=$'\t' read -r _ label verlabel _ <<< "$line"
  (( ${#label} > label_w )) && label_w=${#label}
  (( ${#verlabel} > ver_w )) && ver_w=${#verlabel}
done

if (( ${#waiting[@]} )); then
  echo "${Y}Still waiting (${#waiting[@]}, less than $DELAY_DAYS days at this version):${R}"
  if (( VERBOSE )); then
    print_list waiting "${waiting[@]}"
  else
    print_summary "${waiting[@]}"
    echo "  ${D}Run with -v to list each one.${R}"
  fi
  echo
fi

if (( rpm_held )); then
  echo "${Y}$rpm_held system update(s) are ready but can't be scheduled now.${R}"
  echo "$rpm_blocked"
  echo
fi

if (( ${#ready[@]} == 0 )); then
  (( rpm_held )) || echo "Nothing has been pending for $DELAY_DAYS+ days yet."
  exit 0
fi

echo "${G}Ready to update (same version pending for $DELAY_DAYS+ days):${R}"
print_list ready "${ready[@]}"
echo

# Preview of everything dnf would change, dependencies included. Nothing is installed.
if (( ${#rpm_nevras[@]} )); then
  echo "${D}Full list of system changes (preview only, nothing is installed now):${R}"
  preview=$(dnf upgrade --assumeno "${rpm_nevras[@]}" 2>&1)
  if grep -q -i 'superuser privileges' <<< "$preview"; then
    echo "(This dnf version needs admin rights for the preview; skipped.)"
  else
    grep -v '^Operation aborted' <<< "$preview"
    echo

    # Dependencies come at their newest version. Point out those still waiting on their own clock.
    waiting_deps=()
    while IFS=$'\t' read -r na evr; do
      [[ -n "${na:-}" && "${waiting_rpm[$na]:-}" == "$evr"$'\t'* ]] || continue
      waiting_deps+=("rpm"$'\t'"${na%.*}"$'\t'"$evr"$'\t'"${waiting_rpm[$na]#*$'\t'}")
    done < <(awk -v OFS='\t' '/^ [^ ]/ && NF >= 4 { sub(/^0:/, "", $3); print $1 "." $2, $3 }' <<< "$preview")
    if (( ${#waiting_deps[@]} )); then
      echo "${Y}Still waiting, but would be installed now as a dependency of the updates above:${R}"
      print_list waiting "${waiting_deps[@]}"
      echo "Answer n to keep waiting for them."
    fi
  fi
  echo
fi

# --- Ask (never installs when not run from a terminal) --------------------------
if [[ ! -t 0 ]]; then
  echo "Not running in a terminal, so nothing was installed. Run it yourself to update."
  exit 0
fi
read -r -p "Update these ${#ready[@]} item(s)? [Y/n] " answer || answer=n
case "${answer:-y}" in
  [Yy]|[Yy][Ee][Ss]) ;;
  *) echo "Skipped. They stay on the list (with their dates) for next time."; exit 0 ;;
esac

status=0

# --- Flatpak: update now, to the exact build that waited -----------------------
# Running apps keep their current version until they are closed.
# If the remote's current build is no longer the one that waited, that app is skipped.
# Its runtime and extensions are not updated along with it (they wait on their own clocks),
# unless the new build needs a runtime that isn't installed at all.
# Installing a specific build system-wide needs root, so system Flatpaks are updated with sudo.
update_flatpaks() {   # $1 = system|user, $2/$3 = names of the targets and commits arrays
  local inst=$1 i remote ref full runtime deps where as_root=()
  local -n targets=$2 commits=$3
  (( ${#targets[@]} )) || return 0
  [[ $inst == system ]] && as_root=(sudo)
  echo; echo "${B}Flatpak ($inst)${R}:"
  for i in "${!targets[@]}"; do
    read -r remote ref <<< "${targets[$i]}"
    full=$(flatpak remote-info --"$inst" --show-commit "$remote" "$ref" 2>/dev/null)
    if [[ -z "$full" ]]; then
      echo "$ref: could not reach remote \"$remote\"; skipped."
      status=1
      continue
    elif [[ "$full" != "${commits[$i]}"* ]]; then
      echo "$ref: a newer build was published since it was checked; skipped (it starts waiting from the next run)."
      continue
    fi
    # A system app can only use a system runtime; a user app can use either.
    deps=(--no-deps)
    runtime=$(flatpak remote-info --"$inst" --show-runtime --commit="$full" "$remote" "$ref" 2>/dev/null)
    where=(); [[ $inst == system ]] && where=(--system)
    if [[ -n "$runtime" ]] && ! flatpak info "${where[@]}" "$runtime" >/dev/null 2>&1; then deps=(); fi
    "${as_root[@]}" flatpak update -y --"$inst" --no-related "${deps[@]}" --commit="$full" "$ref" || status=1
  done
}
update_flatpaks system fp_system_targets fp_system_commits
update_flatpaks user   fp_user_targets   fp_user_commits

# --- System packages: download now, install on the next restart ---------------
if (( ${#rpm_ids[@]} )); then
  echo
  echo "${B}System packages${R}: downloading now, to be installed on the next restart."

  # If interrupted before the update is fully scheduled, undo it: remove the half-checked list so the
  # desktop's shut down menu can't install it, and cancel a trigger that already went through.
  # "sudo -n" never asks for the password; if it can't, the user is told what to run.
  on_interrupt() {
    local cancel=(pkgcli offline-update cancel); [[ $PK == pkcon ]] && cancel=(pkcon offline-cancel)
    echo
    sudo -n rm -f "$PK_PREPARED" 2>/dev/null \
      || echo "Interrupted. To discard the partial download, run: sudo rm -f $PK_PREPARED" >&2
    if offline_scheduled; then
      sudo -n "${cancel[@]}" >/dev/null 2>&1 || echo "To cancel the scheduled update, run: sudo ${cancel[*]}" >&2
    fi
    exit 130
  }
  trap on_interrupt INT TERM

  # Start from an empty list, so only what this run downloads can be installed.
  if pk_clear_prepared && pk_refresh >/dev/null && pk_download "${rpm_ids[@]}"; then
    if ! pk_prepared_matches "${rpm_ids[@]}"; then
      pk_cancel >/dev/null 2>&1
      pk_clear_prepared
      echo "${Y}The prepared system update could not be confirmed as the versions that waited, so it was cancelled.${R}"
      status=1
    elif pk_trigger; then
      trap - INT TERM
      boot_id > "$OFFLINE_MARK"
      echo
      echo "${G}Scheduled.${R} When you're done, restart or shut down from your desktop's menu and choose the option to install updates."
      echo "${D}If you restart without that option, the updates may not be installed; this script will then offer them again.${R}"
    else
      pk_clear_prepared
      status=1
    fi
  else
    pk_clear_prepared
    echo "${Y}The system updates could not be prepared (see the messages above).${R}"
    echo "If a package changed in the meantime, run the script again: that one waits again, the rest is offered."
    status=1
  fi
  trap - INT TERM
fi

echo
if (( status == 0 )); then echo "${G}Done.${R}"; else echo "${Y}Finished, but something reported an error (see above).${R}"; fi
exit $status
