# Atlas — Omarchy plugin

Live interactive **RAM, CPU, GPU memory, and Disk I/O treemap** built natively
inside `omarchy-shell`.

![Atlas live RAM treemap with ScreencopyView window preview](preview.png)

Groups running processes by Hyprland workspace and application using real
Linux `/proc` Proportional Set Size (PSS), CPU tick deltas, deduplicated
`/proc/<pid>/fdinfo` DRM GPU memory & engine usage, `/proc/<pid>/io`, listening
ports (`ss`), and live Wayland `ScreencopyView` window previews—with zero
background daemon, zero root privileges, and zero network access.

## Install

```bash
omarchy plugin add https://github.com/newtorob/omarchy-atlas --enable
```

Verify locally before publishing or after editing:

```bash
omarchy plugin validate ~/.config/omarchy/plugins/newtorob.atlas
```

### Recommended Hyprland keybinding

Add to `~/.config/hypr/bindings.lua` (Omarchy 4 / Hyprland Lua):

```lua
o.bind("SUPER + SHIFT + M", "Open Atlas system treemap", hl.dsp.exec_cmd("omarchy-shell shell toggle newtorob.atlas"))
```

## Bar widget

![Atlas bar widget showing one frozen application](docs/bar-frozen.png)

Supports both horizontal and vertical bars and adapts to dark and light
Omarchy themes. When any app is paused with `SIGSTOP`, the pill highlights in
icy blue with the live frozen count (`Atlas · ❄1`).

| Click | Action |
|---|---|
| **Left-click** | Open or close the live treemap overlay |
| **Right-click** | Thaw all frozen apps (or open directly to `CPU` view if none are frozen) |
| **Middle-click** | Open directly to `GPU` memory view |

## Live treemap & inspector

Switch views (`1`–`4`) to watch every block smoothly glide and reflow at 60fps:

- **`1` RAM (PSS)** — Proportional Set Size from `/proc/<pid>/smaps_rollup` (falls back to RSS for non-owned processes) so multi-process apps like Chromium aren't double-counted.
- **`2` CPU** — Real per-app CPU share across all cores.
- **`3` GPU** — Deduplicated per-process DRM resident memory and GPU engine % straight from `/proc/<pid>/fdinfo` (works on modern Intel & AMD drivers without root).
- **`4` Disk I/O** — Live read/write MB/s and cumulative totals from `/proc/<pid>/io`.

![GPU memory treemap showing deduplicated DRM resident memory](docs/gpu.png)

### Freeze (`SIGSTOP`) & Thaw (`SIGCONT`)

Right-click any user app tile (or press `F`) to pause its entire process tree
down to **0.0% CPU** without losing tabs, terminal sessions, or window state.
Frozen tiles frost over with icy stripes and stay pinned on the canvas so you
can wake them in <20ms with `F` or **`❄ Thaw All`** (`T`).

![Frozen application tile with icy stripes and Thaw All pill](docs/frozen.png)

## Controls

| Key / Gesture | Action |
|---|---|
| `1` `2` `3` `4` | Switch treemap mode (`RAM`, `CPU`, `GPU`, `Disk I/O`) |
| Click / `Tab` / Arrows | Select a block to inspect (shows live `ScreencopyView` preview, listening ports, and top PIDs) |
| Double-click / `Enter` | Focus the selected Hyprland window and close Atlas |
| Right-click / `F` | Freeze (`SIGSTOP`) or thaw (`SIGCONT`) the selected user app |
| `T` | Thaw all frozen apps |
| `K` (twice) | Two-step confirmation before sending `SIGTERM` |
| `Space` | Pause or resume live sampling |
| `Esc` / click outside | Close overlay (sampling stops immediately when closed—0% idle CPU) |

## Summon IPC actions

```bash
omarchy-shell shell toggle newtorob.atlas
omarchy-shell shell summon newtorob.atlas '{"action":"open","metric":"ram"}'
omarchy-shell shell summon newtorob.atlas '{"action":"open","metric":"cpu"}'
omarchy-shell shell summon newtorob.atlas '{"action":"open","metric":"gpu"}'
omarchy-shell shell summon newtorob.atlas '{"action":"open","metric":"io"}'
omarchy-shell shell summon newtorob.atlas '{"action":"thawAll"}'
```

## Settings

Configured via `Super + Space → Setup → Plugins` or inline in
`~/.config/omarchy/shell.json`:

| Key | Default | Description |
|---|---|---|
| `showLabel` | `true` | Show the `Atlas` label and frozen count beside the treemap icon |
| `defaultMetric` | `"ram"` | Opening treemap view (`ram`, `cpu`, `gpu`, `io`) |
| `refreshIntervalMs` | `1500` | Live sampling cadence while the overlay is open (`750`–`5000` ms) |
| `showSystemProcs` | `true` | Include protected compositor/system processes in the treemap (always non-signallable) |

## Safety, requirements & privacy

- **Requirements:** Omarchy 4 (`omarchy-shell` / Quickshell), Hyprland, Python 3 (stdlib only, zero third-party packages), and `ss` (`iproute2`, included in Omarchy).
- **Zero idle overhead:** Sampling runs only while the overlay is open; closing Atlas stops the timer immediately.
- **Verified signaling guardrails:** `probe.py` never elevates privileges, never writes to `/tmp` or shared temp directories, and binds verification and signaling to a single Linux kernel process handle (`os.pidfd_open` + `signal.pidfd_send_signal`), re-checking UID ownership, a protected process allowlist (`Hyprland`, `omarchy-shell`, `quickshell`, `systemd-*`, `dbus-*`, `pipewire`, `wireplumber`, `tailscaled`, `sshd`, `uwsm`, etc.), and `/proc/<pid>/stat` `starttime` on that handle before delivering any signal. Already-stopped processes (`T`/`t`) are never claimed by Atlas; Atlas-owned freezes are persisted atomically under `flock` in `~/.local/state/omarchy-atlas/owned-frozen.json` (`0600` in a verified `0700` dir, `O_NOFOLLOW`), retained on failed thaw, and coordinated with any in-flight freeze job (`--session` fence + `pidfd` wait) so unload cleanup resumes only Atlas-owned freezes.
- **100% local:** Zero network requests, zero telemetry. Only `~/.local/state/omarchy-atlas/state.json` (bar summary, written atomically via Quickshell `FileView`) and `~/.local/state/omarchy-atlas/owned-frozen.json` + `.lock` (Atlas-owned freeze recovery state, `0600` inside `0700`) are stored locally.

## Uninstall

```bash
omarchy plugin remove newtorob.atlas
```

## License

AGPL-3.0 — see [LICENSE](LICENSE).
