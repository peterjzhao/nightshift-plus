# nightshift-plus

Keeps going where macOS Night Shift stops. While Night Shift is on, it takes out all blue, then slowly
deepens to red-orange. It eases back out before Night Shift ends. It changes color only and leaves
brightness to you.

Mac only. Built and used on macOS 26 with an M5 Pro; other Macs and macOS versions are untested. It relies on
private Apple APIs, so a macOS update can break it.

## Install

1. Install Apple's command line tools if you don't have them: `xcode-select --install`
2. Set Night Shift's hours in System Settings > Displays > Night Shift. Choose the **Custom** schedule
   (for example 11 PM to 7 AM). The "Sunset to Sunrise" schedule isn't supported.
3. Build and start it:

   ```bash
   git clone https://github.com/peterjzhao/nightshift-plus.git
   cd nightshift-plus
   ./install.sh
   ```

It starts at login from then on. To update, run `git pull` and then `./install.sh` again.

## Use

The command is installed at `~/bin/nightshift-plus`.

| Command | What it does |
| --- | --- |
| `status` | Shows what it's doing now |
| `preview [seconds]` | Shows the deepest point right now (10 seconds by default) |
| `off` | Stops for tonight |
| `on` | Resumes, and cancels a preview |
| `set green <0-100>` | Green left at the deepest point (default 15; 0 is pure red) |
| `set ramp-in <minutes>` | Time to reach the deepest point (default 120) |
| `set ramp-out <minutes>` | Time to ease back out before Night Shift ends (default 60) |

To change the hours, change Night Shift's schedule; the helper follows it.

It pauses while an external monitor (or a TV, or Sidecar) is connected and picks up again when it's
unplugged. macOS's Color Filters apply to every screen at once, and the per-screen alternative (gamma
tables) is broken on M5 Macs running macOS 26 (Apple FB22273730). While it's paused, Night Shift itself
still warms every screen.

Switching Color Filters off in System Settings > Accessibility > Display also stops it for tonight. macOS shows
a "Color Filters" banner when it starts and when it ends.

## Uninstall

```bash
launchctl bootout gui/$UID/com.user.nightshiftplus
rm ~/Library/LaunchAgents/com.user.nightshiftplus.plist ~/bin/nightshift-plus
rm -r ~/Library/Application\ Support/NightShiftPlus
```

The first line also puts your Color Filters back.
