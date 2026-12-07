# fedora-update-cooldown

**A cooldown for Fedora and Flatpak updates: install each update only after it has gone a week without a newer version replacing it.**

`fedora-update-cooldown.sh` offers system (`dnf`) and Flatpak updates only after each one has stayed at the same version for 7 days. It never installs anything without asking.

*Not affiliated with or endorsed by the Fedora Project.*

```text
$ ./fedora-update-cooldown.sh
Checking for pending updates...

Still waiting (14, less than 7 days at this version):
  System packages (dnf)      12   first one ready in 2 days
  Flatpak (system)            2   first one ready in 3 days
  Run with -v to list each one.

Ready to update (same version pending for 7+ days):
  System packages (dnf)
    libbar                1.8.0-3.fc44  First seen: 8 days ago
    libfoo                2.4.1-1.fc44  First seen: 8 days ago
  Flatpak (system)
    org.example.Chat      5.2.0         First seen: 8 days ago

Full list of system changes (preview only, nothing is installed now):
Upgrading:
 libbar              x86_64   1.8.0-3.fc44     updates    128.9 KiB
 libfoo              x86_64   2.4.1-1.fc44     updates    310.2 KiB

Update these 3 item(s)? [Y/n]
```

## Why

Fedora moves fast. Once in a while a fresh update needs a follow-up fix a few days later. Giving every update a week to settle avoids most of those, much like the "minimum release age" setting in package managers such as pnpm. If a newer version comes out while one is waiting, the clock starts over, so you only install versions that went a whole week unchanged.

It can't tell a good update from a bad one; it only waits. See [Trade-offs](#trade-offs).

## How it works

```mermaid
flowchart TD
    A[Update appears] --> B[Waiting:<br/>date first seen is recorded]
    B --> C{Newer version<br/>within 7 days?}
    C -- yes --> A
    C -- no --> D[Ready:<br/>you are asked Y/n]
    D --> E[Flatpaks:<br/>updated now]
    D --> F[System packages:<br/>installed at next restart]
```

- **Flatpaks** are updated right away. An app that is open keeps running its current version until you close it.
- **System packages** are never installed while you work. They're downloaded, then installed when you restart or shut down with your desktop's "install updates" option, the same way GNOME Software and KDE Discover do it.
- Only the exact version that waited is installed. If a newer build has appeared in the meantime, a Flatpak is skipped; for system packages, nothing is scheduled that time. Either way, the next run makes the changed item wait again and offers the rest.
- Release upgrades (e.g. Fedora 44 to 45) are never started by the script; do those yourself. If your software center has already downloaded one, system updates are held until you install or cancel it.

## Requirements

- Fedora 41 or newer (Workstation, KDE Plasma or another desktop edition), with `dnf5` and PackageKit, both installed by default.
- A desktop whose restart / shut down menu offers to install updates (GNOME, KDE Plasma).
- Flatpak is optional.

Not supported: atomic editions (Silverblue, Kinoite, Bazzite), minimal or server installs without PackageKit, other distributions.

## Getting started

> [!IMPORTANT]
> Turn off automatic updates in your software center, or it will install updates without waiting.
> GNOME: *Software → Preferences → Automatic Updates*, turned off. KDE: *System Settings → Software Update → Update software*, set to *Manually*.

Download the script from the [latest release](https://github.com/ArgiesDario/fedora-update-cooldown/releases/latest) and run it:

```bash
curl -LO https://github.com/ArgiesDario/fedora-update-cooldown/releases/latest/download/fedora-update-cooldown.sh
chmod +x fedora-update-cooldown.sh
./fedora-update-cooldown.sh
```

| Command | What it does |
|---|---|
| `./fedora-update-cooldown.sh` | Show what's waiting and what's ready, then ask `Y/n` |
| `./fedora-update-cooldown.sh -d 10` | Use a 10-day delay for this run (`--days`) |
| `./fedora-update-cooldown.sh -s` | Only record what's pending, then exit (`--scan-only`) |
| `./fedora-update-cooldown.sh -v` | Also list each update that is still waiting, not just a count per source (`--verbose`) |
| `./fedora-update-cooldown.sh -h` | Show help |

To change the delay permanently, add `export DELAY_DAYS=10` to your `~/.bashrc`.

After answering `Y`, restart or shut down from your desktop's menu and choose **Restart & Install Updates** (GNOME) or **Install Updates and Restart / Shut Down** (KDE). If you restart without that option, the updates may not be installed; the script then simply offers them again.

## Record updates automatically (recommended)

> [!IMPORTANT]
> Set this up once, right after downloading the script. The 7-day clock only starts when the script first *sees* an update, so without the timer an update's week only begins the next time you run the script by hand.

A small systemd user timer runs `fedora-update-cooldown.sh -s` shortly after login and once a day. That run only records; it never installs anything and never asks for a password.

### Set up the timer

```bash
mkdir -p ~/.local/bin ~/.config/systemd/user
install -m 755 fedora-update-cooldown.sh ~/.local/bin/

cat > ~/.config/systemd/user/fedora-update-cooldown.service <<'EOF'
[Unit]
Description=Record pending updates for fedora-update-cooldown

[Service]
Type=oneshot
ExecStart=%h/.local/bin/fedora-update-cooldown.sh -s
EOF

cat > ~/.config/systemd/user/fedora-update-cooldown.timer <<'EOF'
[Unit]
Description=Run fedora-update-cooldown -s after login and daily

[Timer]
OnStartupSec=5min
OnCalendar=daily
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl --user daemon-reload
systemctl --user enable --now fedora-update-cooldown.timer
```

| To | Run |
|---|---|
| See when it last ran | `systemctl --user list-timers fedora-update-cooldown.timer` |
| See what it recorded | `journalctl --user -u fedora-update-cooldown.service -n 20` |
| Turn it off | `systemctl --user disable --now fedora-update-cooldown.timer` |

If you're offline when it runs, nothing changes and it tries again next time.

## Permissions and data

The script asks for your password only after you answer `Y`, and only if system packages or system-wide Flatpaks are included: scheduling system updates, and installing an exact Flatpak build system-wide, need root. Checking, the preview, user Flatpaks and the record don't.

> [!WARNING]
> Don't run it as root (`sudo`, `su`). It refuses, because the record and the Flatpak user apps would be root's instead of yours.

The record of pending updates is a plain-text table in `~/.local/state/fedora-update-cooldown/seen.tsv`. Updates that disappear from the list (for example because a third-party repository was unreachable for a while) keep their date for 14 days, so they don't start over. To reset everything, delete that folder. The script sends nothing anywhere besides the normal traffic of `dnf`, PackageKit and Flatpak.

## Trade-offs

1. **Untested combinations.** You install some updates and not others, so you can end up with a mix of versions nobody tested together, most likely in big projects like KDE Plasma or GNOME. If something acts strange, install all updates from your software center.
2. **Dependencies don't wait.** A ready update can pull in a library that is only days old. If that library is an update still waiting on its own clock, the script points it out below the preview, and you can answer `n`. Brand-new packages pulled in can't be checked, so look at the preview before answering `Y`.
3. **Renamed packages aren't tracked.** Fedora asks you to update fully before each release upgrade, which catches them.
4. **Frequently updated apps can wait a long time**, because every new version restarts the clock. Update them by hand when you like (`flatpak update <app-id>`, or your software center).

> [!CAUTION]
> Security fixes wait too. For a serious, widely reported vulnerability, update the affected package right away from your software center.

## Update the script

Download the latest release again into the same folder; it replaces the old file. If you set up the timer, copy the new version there too:

```bash
curl -LO https://github.com/ArgiesDario/fedora-update-cooldown/releases/latest/download/fedora-update-cooldown.sh
chmod +x fedora-update-cooldown.sh
install -m 755 fedora-update-cooldown.sh ~/.local/bin/
```

The record of pending updates is kept, so nothing loses its waiting time.

## Uninstall

```bash
systemctl --user disable --now fedora-update-cooldown.timer
rm -f ~/.config/systemd/user/fedora-update-cooldown.{service,timer} ~/.local/bin/fedora-update-cooldown.sh
rm -rf ~/.local/state/fedora-update-cooldown
```

Then turn automatic updates back on in your software center if you want them.

## Development

```bash
./tests/run.sh
```

The tests use fake `dnf`, `flatpak` and PackageKit commands, so they need no network or password and change nothing on the system. Fakes can't prove how the real tools behave: after changing the install steps, also try one real update.

## License

Released under the MIT License, see [LICENSE](LICENSE).
