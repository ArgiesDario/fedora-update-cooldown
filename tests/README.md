# Tests

```bash
./tests/run.sh
```

Each test runs `fedora-update-cooldown.sh` in a temporary folder (`COOLDOWN_TEST_ROOT` stands in for `/`), with fake `dnf`, `flatpak`, `pkgcli` and `sudo` from `fakes/`. The fakes return prepared data and log every call, so the tests need no network or password and change nothing on the system. Tests that answer the Y/n question get a terminal through Python's `pty` module.

| Test | What it does | What it covers |
|---|---|---|
| `clock` | Adds an update, moves its date back 8 days, then offers a newer version | New updates wait 7 days; a newer version restarts the clock; waiting updates are counted, and listed one by one only with `-v` |
| `installs_exactly_what_waited` | Answers Y with a system package and a Flatpak ready | PackageKit refreshes its metadata and gets the exact version; an old prepared list is cleared first; Flatpak gets the exact build without its runtime or extensions, through sudo for system installs (the fake, like the real one, refuses otherwise) |
| `restart_result_is_summarized` | Runs after a restart that installed the scheduled updates, then after one that didn't | The result is shown once, with a count instead of the full package list; a restart without installing says so instead of showing an older result |
| `waiting_dependency_is_flagged` | A ready update pulls in an update that is still waiting | The waiting dependency is pointed out below the preview |
| `refuses_different_prepared_version` | PackageKit prepares a newer version than requested | The update is cancelled, the prepared list deleted, nothing scheduled |
| `needs_a_clear_yes` | Runs without a terminal, then answers `n` | Nothing is installed without an explicit yes |
| `offline_changes_nothing` | dnf fails | The script exits with an error and the state file stays unchanged |
| `missing_repo_keeps_dates` | An update disappears for one run, then for 20 days | A briefly unreachable repository doesn't reset dates; long-gone updates are dropped; state from the old name (`delayed-update`) is moved over |
| `unreadable_flatpak_remote` | One Flatpak remote can't be read | The run continues and everything else is recorded |
| `system_updates_held_flatpaks_still_update` | System updates are already scheduled; then a Fedora release upgrade is downloaded but not installed | System updates are held with a message (so the script can't set off a release upgrade); Flatpaks are still updated |

The runner also checks the script's syntax, and runs `shellcheck` if it is installed.

To test another copy of the script: `SCRIPT=/path/to/copy.sh ./tests/run.sh`.

The fakes only copy how the real tools are expected to behave. After changing the install steps, also try one real update.
