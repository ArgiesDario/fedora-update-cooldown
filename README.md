# fedora-update-cooldown

Installs Fedora (`dnf`) and Flatpak updates only after each one has gone 7 days without a newer version. It never installs anything without asking.

*Not affiliated with or endorsed by the Fedora Project.*

```text
$ fedora-update-cooldown.sh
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

Every so often a fresh Fedora update needs a follow-up fix a few days later. Waiting a week avoids most of those, like the "minimum release age" setting in pnpm. If a newer version appears while one is waiting, its clock starts over. The script can't tell a good update from a bad one. It only waits.

## Install

Needs Fedora 41 or newer with GNOME or KDE Plasma. Not for atomic editions (Silverblue, Kinoite, Bazzite) or servers without PackageKit.

> [!IMPORTANT]
> First turn off automatic updates, or your software center installs updates without waiting.\
> GNOME: *Software → Preferences → Automatic Updates*, off.\
> KDE: *System Settings → Software Update → Update software*, *Manually*.

1. Download the script:

   ```bash
   mkdir -p ~/.local/bin
   curl -fLo ~/.local/bin/fedora-update-cooldown.sh https://github.com/ArgiesDario/fedora-update-cooldown/releases/latest/download/fedora-update-cooldown.sh
   chmod +x ~/.local/bin/fedora-update-cooldown.sh
   ```

2. Turn on the timer. An update's 7 days start when the script first sees it, so the timer checks after login and once a day. It only records. It never installs anything or asks for a password.

   ```bash
   mkdir -p ~/.config/systemd/user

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

## Usage

```bash
fedora-update-cooldown.sh
```

It shows what's waiting and what's ready, previews the system changes and asks `Y/n`. After `Y`:

- Flatpaks are updated right away.
- System packages are installed the next time you restart or shut down. Your desktop offers to install them then, so accept. If you don't, the script offers them again next time.

| Option | What it does |
|---|---|
| `-v` | List every waiting update, not just a count |
| `-d 10` | Use a 10-day delay for this run (to keep it: `export DELAY_DAYS=10` in `~/.bashrc`) |
| `-s` | Only record pending updates (what the timer runs) |
| `-V` | Show the version |

## Good to know

- Only the exact version that waited is installed. If a newer one appeared meanwhile, that item waits again.
- It asks for your password only after `Y`, to install system packages and system-wide Flatpaks.
- It never starts a release upgrade (e.g. Fedora 44 to 45). If your software center already downloaded one, system updates are held until you install or cancel it.
- The record of pending updates is in `~/.local/state/fedora-update-cooldown/`. Delete it to start over. Nothing is sent anywhere.

## Trade-offs

> [!CAUTION]
> Security fixes wait too. For a serious vulnerability, update that package right away from your software center.

- **Untested mixes.** You may run versions nobody tested together. If something acts strange, install all updates from your software center.
- **Dependencies don't wait.** A ready update can pull in other packages right away. The script points out upgrades that are still waiting, but not new packages, so check the preview before `Y`.
- **Busy apps can wait a long time**, since every new version restarts the clock. Update them by hand when you like.
- **Renamed packages aren't tracked.** A full update before each release upgrade catches them.

## Update or uninstall

To update, run step 1 again. `fedora-update-cooldown.sh -V` shows which version you have. Your record is kept, so nothing loses its waiting time.

To uninstall:

```bash
systemctl --user disable --now fedora-update-cooldown.timer
rm -f ~/.config/systemd/user/fedora-update-cooldown.{service,timer} ~/.local/bin/fedora-update-cooldown.sh
rm -rf ~/.local/state/fedora-update-cooldown
```

Then turn automatic updates back on if you want them.

## Development

`./tests/run.sh` runs the tests with fake `dnf`, `flatpak` and PackageKit commands, so no network or password is needed. After changing the install steps, also try one real update.

## License

MIT, see [LICENSE](LICENSE).
