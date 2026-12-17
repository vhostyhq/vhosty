# Contributing to vhosty

## What vhosty is for

vhosty gives what runs on a machine private HTTPS names on your tailnet: ports
and named proxies everywhere, and for names nothing else claims, either folders
it serves itself (PHP included) or another web server it forwards to. It can also
put the sites you choose on public domains of your own. That's the line for what
goes in.

**The core**, `bin/vhosty`:
- names: the generated Caddyfile, the certificate and DNS record, Tailscale Serve,
  port routes and named proxies
- sites: parking, links, PHP versions, per-site pins and settings, extensions,
  Octane, worktrees, the `php` command
- forward: sending names to another local server (Herd, Valet, Lerd, any TLD).
  Presets hold data only (a TLD, addresses, a certificate folder), never commands
  that drive the other tool
- publishing: a live copy of a site on a public domain through a Cloudflare
  Tunnel, with its database, deploy script, queue worker and scheduler, each copy
  shut in as a Linux user of its own. For personal sites, not hosting for others.
  Nothing the public can reach runs as the user, and there's no option that makes
  it
- what keeps that working: `doctor`, `update`, logs, `prune`, error pages
- Docker services, as a thin layer over `docker compose` (start, status, backup
  and restore), not a container platform

**Around the core**, `scripts/` and `docs/`: ways to get a machine ready for
vhosty, like `box-setup.sh` for a fresh VM and `instabox.sh` for InstaBox. They
are optional. The core never needs them, and they only use vhosty through its
commands.

**Not planned:**
- hosting for several users on one machine (give each developer a box: see
  [docs/instabox.md](docs/instabox.md))
- a web UI or dashboard
- a long-running vhosty process of its own: Caddy, PHP-FPM, systemd and launchd
  do the running
- managing things vhosty didn't make (your own nginx, databases installed
  outside Docker)

When a change doesn't fit, a script in `scripts/` or a page in `docs/` is often
the better home.

## How the code is kept

- One bash file, compatible with the bash 3.2 that ships with macOS: no
  associative arrays, `mapfile`, `${x,,}` or other bash 4 features. CI runs the
  tests with macOS's own bash.
- `set -euo pipefail` throughout. Watch for `[ cond ] && cmd` as the last line of
  a function or loop (it fails when `cond` is false), and for `$(...)` hiding a
  `die` or losing variables set inside it.
- Everything the user can name (folders, settings) is data: write it into shell
  files with `printf %q`, into the Caddyfile only after `check_folder`, and never
  through `eval`.
- Secrets stay off command lines (curl reads headers with `-K -`).
- Messages say what happened and what to run next.

## Tests

```bash
bats tests/                      # bats-core 1.x
shellcheck --severity=warning bin/vhosty install.sh scripts/*.sh tests/helpers.bash
```

The tests run in a scratch home with a fake `tailscale`, so they don't touch your
setup; `tests/helpers.bash` has the helpers (`vh` runs one of vhosty's functions
with its real shell options). `tests/caddy.bats` runs the generated Caddyfile in a
real Caddy with the DNS plugins (`VHOSTY_TEST_CADDY`, or the one vhosty
installed), and is skipped without one. Add a test with every fix: one that fails
without it.

## Releases

1. Bump `VHOSTY_VERSION` in `bin/vhosty` in a commit titled `vhosty X.Y.Z`.
2. When CI is green on that commit, tag it `vX.Y.Z` and publish a GitHub release
   with notes. A workflow attaches `SHA256SUMS`, which `vhosty update self` and
   `install.sh` check.
