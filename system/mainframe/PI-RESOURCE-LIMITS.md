# Pi resource guardrails (AI tooling can never lock up mainframe)

Budget on an 8 GB / 4-core Pi: Claude and its tools can use at most ~6.1 GB RAM and
3.5 cores in total; production services and the OS always keep >= 1.9 GB and a full core,
plus higher CPU weight.

| Layer | Scope | Limits | Installed at |
|---|---|---|---|
| Per command | every Bash command a bypass-mode or HAPI Claude session runs (incl. subagents and agent worktrees) gets its own `run-*.scope` via the `PreToolUse` hook `~/.claude/hooks/limit-bash.py` | 2.4 GB RAM, 256 MB swap, 1.5 CPU, 1024 tasks, nice 5; heavy dev commands (tsc, tests, builds, playwright, docker build) also wait on the host-wide `flock /tmp/pi-heavy.lock` so only one runs at a time, and are ended after 25 min | `~/.claude/settings.json` |
| All agent commands together | `agents.slice` (user) | 2.4 GB RAM hard, 256 MB swap, 1.5 CPU, weight 20 | `~/.config/systemd/user/agents.slice` (`agents.slice`) |
| HAPI and Claude sessions | `hapi-runner.service` (user) | 1.7 GB RAM hard, 512 MB swap, 2 CPU, weight 30, `OOMPolicy=continue`; together with `agents.slice` below the user cap, so SSH logins always have room | `~/.config/systemd/user/hapi-runner.service.d/60-resource-limits.conf` (`hapi-runner-resource-limits.conf`) |
| Whole user | `user-1000.slice` | 4.2 GB RAM hard, 768 MB swap, 2 CPU, weight 40 | `/etc/systemd/system/user-1000.slice.d/60-mainframe-resource-limits.conf` (`user-resource-limits.conf`) |
| Docker work started by AI | `claude.slice/claude-heavy.slice`; default buildx builder `claude-limited` (container capped 1.8 GB / 1.5 CPU); familjen-ab Playwright container (`--cgroup-parent=claude-heavy.slice --memory=1800m --cpus=1.5`) | 1.9 GB RAM hard, 256 MB swap, 1.5 CPU, weight 20 | `/etc/systemd/system/claude-heavy.slice` |
| System-wide net | `earlyoom` | SIGTERM at <6% avail RAM & <15% swap free; prefers bun/node/vite/tsc/chromium/buildkit; never sshd, docker, Home Assistant, AdGuard, Tailscale, cloudflared, HAPI, Claude | `/etc/default/earlyoom` (`earlyoom.default`) |

Hard caps only (no `MemoryHigh` throttling): a runaway is OOM-killed inside its own cgroup within
seconds instead of slowly throttling every session.

Verified 2026-10-19: a 6 GB allocation from a fresh Claude session was OOM-killed in its scope at
~1.9 GB in ~11 s (load 1.6, production health 200 in 7 ms); 4 busy loops were held to 1.5 CPU.

Nightly housekeeping: `mainframe-maintenance.timer` (04:40) runs `mainframe-maintenance.sh`:
removes unused images beyond the newest 3 per repository once older than 7 days (images in
use and rollback targets stay), prunes build caches older than 3 days and stops idle buildkit
builders, kills dev processes (tsc, test runners, headless browsers, dev servers) older than 6 h,
restarts dockerd when it exceeds 900 MiB (Docker `live-restore` keeps every container running;
verified 2026-11-08: 1393 → 98 MiB, all containers and services stayed up), vacuums the journal
to 500 MB. Logs: `journalctl -u mainframe-maintenance`. `docker-daemon.json` also caps container
logs at 3 × 10 MB.

Restore on a fresh install:

    sudo cp claude-heavy.slice /etc/systemd/system/
    sudo cp user-resource-limits.conf /etc/systemd/system/user-1000.slice.d/60-mainframe-resource-limits.conf
    mkdir -p ~/.config/systemd/user/hapi-runner.service.d
    cp hapi-runner-resource-limits.conf ~/.config/systemd/user/hapi-runner.service.d/60-resource-limits.conf
    cp agents.slice ~/.config/systemd/user/
    sudo systemctl mask tmp.mount   # /tmp on the disk, from the next boot
    sudo install -m 644 docker-daemon.json /etc/docker/daemon.json && sudo systemctl reload docker
    sudo install -m 755 mainframe-maintenance.sh /usr/local/sbin/mainframe-maintenance
    sudo install -m 644 mainframe-maintenance.service mainframe-maintenance.timer /etc/systemd/system/
    sudo systemctl daemon-reload && sudo systemctl enable --now mainframe-maintenance.timer
    sudo apt-get install -y earlyoom && sudo cp earlyoom.default /etc/default/earlyoom
    sudo systemctl daemon-reload && systemctl --user daemon-reload && sudo systemctl restart earlyoom
    docker buildx create --name claude-limited --driver docker-container \
      --driver-opt memory=1800m --driver-opt cpu-quota=150000 --driver-opt cpu-period=100000 --bootstrap
    docker buildx use --default claude-limited

2026-11-08 (Pi hanging during heavy multi-agent development): parallel `tsc` runs from several
agents hit the user-slice cap (OOM-kills) and pushed ~1.5 GB into zram, whose compression ate CPU.
Changes: heavy commands serialized via the hook lock; per-command swap 512 → 256 MB; images and
tests build in GitHub CI only (see global CLAUDE.md), so the local buildx builders are stopped
and 33 GB build cache, 275 dangling images and old rollback tags (keep newest 3 per app) pruned.
dockerd had grown to ~1.7 GB RSS (422 images); it only shrinks on a docker restart.

2026-12-22 (HAPI session offline): two parallel `tsc` runs filled the `hapi-runner.service` cgroup, and
hapi and claude hung in reclaim without an OOM kill. HAPI starts claude with `--permission-mode default`
and approves prompts itself, so the hook, which only matched `bypassPermissions`, never capped or queued
its commands. Changes: the hook also wraps when `HAPI_SESSION_ID` is set (HAPI still decides on the
permission) and inside agent worktrees; `OOMPolicy=continue`, so one OOM-killed command no longer
restarts the runner (5 restarts in 2 days). Check: `cat /proc/self/cgroup` run by a HAPI session must
show a `run-*.scope`, not `hapi-runner.service`.

2026-12-29 (SSH and HAPI unresponsive, production fine, power-cycled): `/tmp` was a tmpfs, so its files were RAM
charged to `user-1000.slice`. In a week they grew to 2 GB (1.7 GB of it bun's `/tmp/node-compile-cache`), half of
the 4.2 GB user cap. `tsc` needs about 2 GB, so it ground for hours at the cap, evicting the program pages of
sshd, zsh, HAPI and claude, which share that cap: reclaim always freed something, so no OOM kill for up to 2 h.
Two `tsc` runs also got past the queue (`node_modules/.bin/tsc`, a wrapper script). Changes: `/tmp` on the disk
(`tmp.mount` masked; tmpfiles clears it after 10 days); commands moved to `agents.slice`, whose cap plus HAPI's is
below the user cap; the hook also queues tools called by path and in loops, ends them after 25 min, and
`flock -o` keeps started servers from holding the lock. Verified: 3 x 1.5 GB allocations plus constant disk reads
were OOM-killed inside `agents.slice` while a login shell took 43-105 ms and the app answered in 2-7 ms.
Check: `findmnt -T /tmp` shows ext4, `cat /proc/self/cgroup` from a session command shows `agents.slice`.
