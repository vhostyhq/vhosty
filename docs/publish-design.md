# Publishing sites to the internet: design sketch

Status: built (Linux), tested with a fake Cloudflare API and a real Caddy
(`tests/publish.bats`), and the isolation by hand in a VM. Changes from the sketch below,
found while building:

- **Live copies are isolated from the start**, each as a Linux user of its own:
  [Isolation](#isolation) replaces "same user" and what followed from it. They're in
  `/srv/vhosty/<domain>/app`, not `~/Live`, there's no `--path`, and their databases
  aren't on dev's Docker services.
- **Workers and the scheduler run only while a domain is public**, not while it's
  staged. A staged copy of a site moving off another server would otherwise send its
  mail and run its jobs alongside that server.
- **The tunnel's token is in `~/.vhosty/tunnel.env`**, not `~/.vhosty/.env`, which
  Caddy reads.
- **PHP gets the visitor's address as `REMOTE_ADDR`**, and `X-Forwarded-For` is set to
  it too, so Laravel sees the visitor whether or not it trusts proxies. Caddy's
  `php_fastcgi` otherwise sends `X-Forwarded-For: 127.0.0.1`, which a `trustProxies(at:
  '*')` app would take as the visitor.
- **`www` is published only at a zone's apex**: Cloudflare's free certificate covers
  one level below the zone, not `www.blog.example.com`.

## Goal

Put chosen sites on public domains, served from the vhosty machine through a
Cloudflare Tunnel:

```
/srv/vhosty/example.com/app (a live copy of ~/Dev/portfolio)  →  https://example.com (anyone)
```

- Dev stays dev. A published domain serves its own **live copy** of the site,
  with its own database and a production `.env`. Editing, branching or breaking
  the dev folder never touches what's public.
- Nothing is opened on the router, and the home IP stays hidden. `cloudflared`
  connects out to Cloudflare, and Cloudflare carries visitors' requests back.
- Private stays private. Public requests can reach the published domains and
  nothing else: no dev sites, ports, proxies or Mailpit, whatever `Host` they send.
- Moving a site off other hosting (a Forge server, say) is safe to try:
  unpublishing puts the domain's old DNS records back.

The domain has to be on Cloudflare, and vhosty's token needs **Account →
Cloudflare Tunnel → Edit** and **Zone → DNS → Edit** for that zone.

## Scope

vhosty so far is private names on the tailnet. This adds public domains for sites
you choose, so CONTRIBUTING.md's first line becomes something like: "vhosty gives
what runs on a machine private HTTPS names on your tailnet, and public domains for
the sites you choose." Publishing is for personal sites on an always-on machine,
not hosting with uptime promises. The README says so plainly.

It goes in the core, not `scripts/`, because it needs the Caddyfile, PHP-FPM and
the site settings, which only the core writes.

## Commands

```bash
vhosty publish example.com portfolio          # live copy of portfolio, then public at example.com
vhosty publish example.com portfolio --stage  # live copy only: try it at https://example-com.vhosty.link
vhosty publish example.com                    # a staged copy goes public
vhosty deploy example.com                     # run its deploy script (git pull, build, migrate)
vhosty deploy example.com --env               # edit its .env
vhosty run example.com php artisan about      # a command in the live copy, as its user
vhosty published                              # what's public, and what's staged
vhosty unpublish example.com                  # off the internet; the old DNS records come back
vhosty unpublish example.com --delete         # …and remove the live copy and its database
```

Options for the first `publish`:

| | |
|---|---|
| `--branch B` | Check out B instead of the remote's default branch |
| `--copy-db` | Copy the dev database instead of starting empty and migrating |
| `--import-db FILE` | Load a dump (`.sql` or `.sql.gz`), e.g. from the server it's moving off |
| `--writable DIR` | A folder the running site may write to, besides the usual ones |
| `--redis` | A Redis of its own, for an app whose `.env` doesn't show it needs one |
| `--no-www` | Leave `www.<domain>` alone (by default it's published too and redirects to the bare domain) |
| `--overwrite-dns` | Replace existing records for the domain (see DNS below) |
| `--stage` | Stop before DNS: the copy only answers privately |

The private preview name is the domain with dots turned into dashes, so a staged
or published `example.com` is also `https://example-com.vhosty.link` on the tailnet.

## The live copy

`vhosty publish <domain> <site>` on a domain with no live copy yet:

1. **User and folder.** `vhs-<name>`, and `/srv/vhosty/<domain>/app`, which is
   vhosty's, not a parked folder: live copies have a recorded domain, so a folder
   dropped in there never goes public by accident.
2. **Code.** `git clone` from the dev checkout's `origin` URL, at `--branch` or the
   remote's default branch. So live gets what's pushed, never uncommitted work.
   A clone rather than `git worktree add`, so the two share nothing: no `.git`,
   no branch locks, no `gc` surprises. A site that isn't in git, or has no remote,
   is copied with `rsync`, leaving out `.git`, `.env`, `vendor`, `node_modules`
   and other ignored files.
3. **Database.** A Postgres container of its own (`~/.vhosty/live/<domain>/services`), a
   database on the MySQL server that live copies share (`~/.vhosty/live-mysql/<image>`),
   or a sqlite file. Both servers run dev's image, on a port of `127.0.0.1` from 48100 up,
   with random passwords. Empty and migrated by default; `--copy-db`
   copies dev's, `--import-db` loads a dump. Databases outside vhosty's Docker
   services stop it, as `worktree add` does. Redis the same way, if the app uses it.
4. **`.env`.** Dev's `.env` copied, then `APP_ENV=production`, `APP_DEBUG=false`,
   a new `APP_KEY`, `APP_URL=https://<domain>`, the new database, and
   `LOG_LEVEL=warning`. Then a list of what still looks like dev: mail pointed at
   Mailpit (live mail would be caught, not sent), `localhost` or `.vhosty.link`
   URLs, test-mode payment keys (`sk_test_`, `pk_test_`). Those are left for you
   to fix, by name and never by value.
5. **Build.** The deploy script (below), written for the site and run once: `composer install --no-dev`; `npm ci` and
   `npm run build` when `package.json` has a build script; `php artisan migrate
   --force`, `storage:link`, `optimize`. Any step failing stops before anything
   goes public, and says which step and how to rerun it.
6. **Site.** Linked as a vhosty site, with the dev site's PHP version and settings
   (pin, ini, extensions), so `vhosty php`, `ini`, `logs` and `octane` work on it
   by its preview name.

Then DNS (below), unless `--stage`.

## Deploy scripts

Each live copy has a deploy script, as on Forge: plain bash that you can read and
change. `vhosty deploy <domain>` runs it; the first `publish` runs it too, after the
clone, the database and the `.env`, so there's one build path, not two.

```bash
vhosty deploy example.com            # run it
vhosty deploy example.com --edit     # change it ($EDITOR)
vhosty deploy example.com --show     # print it
```

The script lives with vhosty's settings for the live copy,
`~/.vhosty/live/example.com/deploy.sh`, not in the repo, so it can differ per machine
and a pushed commit can't change what runs. A project that keeps its own script in
the repo just calls it from there (`bash scripts/deploy.sh`).

`publish` writes it from what's in the site, so it's only as long as it needs to be.
For a Laravel app with a frontend:

```bash
# Deploy script for example.com. `vhosty deploy example.com` runs it in
# /srv/vhosty/example.com/app, as its user, and stops at the first command that fails.
# Change it with: vhosty deploy example.com --edit

git pull --ff-only origin "$VHOSTY_BRANCH"

composer install --no-dev --no-interaction --prefer-dist --optimize-autoloader

npm ci
npm run build

# php artisan down --retry=15     # maintenance mode while it runs, if you want it
php artisan migrate --force
[ -e public/storage ] || php artisan storage:link
php artisan optimize
php artisan queue:restart
# php artisan up
```

A static site gets only the `git pull`, or a build if it has one.

How it runs:
- `bash -euo pipefail`, in the live folder, as the site's user in its sandbox, with output on screen and in
  `~/.vhosty/logs/deploy-<domain>.log`.
- `php` and `composer` are the live copy's PHP version.
- Variables: `VHOSTY_DOMAIN`, `VHOSTY_BRANCH`, `VHOSTY_LIVE_DIR`, `VHOSTY_SITE` (the
  preview name), and `VHOSTY_FIRST_DEPLOY=1` on the first run, for steps such as
  seeding that should happen once.
- Before running it, `deploy` stops on a live copy with local changes, so a hand
  fix there isn't lost to the pull. `--force` runs anyway.
- If it fails, the site stays as the failed step left it (deploys run in place) and
  vhosty says which line failed. `published` and `doctor` show the last deploy's
  result and commit.

Pushing to deploy (a webhook through the tunnel, like Forge's quick deploy) can
come later; it would run the same script.

Moving files from the old server (uploads in `storage/app`, say) is left to `tar`
through `vhosty run`; the README shows how. vhosty doesn't log in to other servers.

## Queues and the scheduler

A Laravel queue worker runs one app's code, so one worker can't serve every site.
Each live copy whose `.env` uses a real queue (`QUEUE_CONNECTION` not `sync`) gets a
small worker service, `vhosty-queue-<name>.service`, running
`php artisan queue:work --sleep=3 --tries=3 --max-time=3600`. That's about 50 MB idle.
`deploy` runs `queue:restart` so the workers pick up new code.

The scheduler is a timer per Laravel site, `vhosty-schedule-<name>.timer`, that runs
its `schedule:run` each minute, as the site's user. Sites with nothing scheduled cost a
PHP start.

Both are systemd system services, which start on boot. `doctor` checks both, and
`vhosty logs` reads the worker's log.

## The tunnel

One named tunnel per machine, `vhosty-<hostname>`, created on the first publish and
reused after. Its token goes in `~/.vhosty/tunnel.env`, which is installed where only
`cloudflared`'s unit reads it, never on a command line. `cloudflared` is downloaded into
`~/.vhosty/bin` and runs as `vhosty-cloudflared.service`, starting on boot.
Unlike the October share prototype, it stays up while anything is published.

The tunnel's config (remote-managed through the API) has one rule: every hostname
to `http://127.0.0.1:48081`. Which hostnames exist is decided by DNS and by Caddy,
so publishing a domain doesn't touch the tunnel at all.

`vhosty update` updates `cloudflared` too.

## Caddy: a separate public listener

The public side gets a Caddy of its own, `vhosty-web`, on `127.0.0.1:48081`, plain
HTTP (Cloudflare ends TLS at its edge, and the tunnel itself is encrypted). It knows
only the published domains:

```caddy
http://example.com:48081 {
	# the live copy, as any vhosty PHP site, with the public request details
}
http://www.example.com:48081 {
	redir https://example.com{uri} permanent
}
http://:48081 {
	respond 404
}
```

- Nothing else is in that server, so a forged `Host` can only ever land on a
  published domain or the 404. The private `*.vhosty.link` server is untouched.
  `tests/publish.bats` proves it: a real Caddy, a forged `Host` for a dev site on
  48081, a 404.
- Laravel needs to see `https`, the domain, and the visitor's address. The server
  trusts `127.0.0.1` (only `cloudflared` reaches it) and takes the address from
  Cloudflare's `CF-Connecting-IP`. PHP gets it as `REMOTE_ADDR`, with `HTTPS=on`, so
  Laravel needs no `trustProxies`.
- A second port, `127.0.0.1:48082`, serves the private previews: your own Caddy proxies
  `example-com.vhosty.link` to it, and never opens a live copy's files itself.
- Error pages for public names are Laravel's own (debug is off); the "no site" page
  never shows on 48081.
- Static sites work the same, with dotfiles blocked as for private sites.

## DNS

For `example.com`, publishing sets proxied CNAMEs to `<tunnel-id>.cfargotunnel.com`
for `example.com` and `www.example.com`. Cloudflare flattens the CNAME at the bare
domain.

- **Existing records.** A domain moving off other hosting already has A, AAAA or
  CNAME records there. vhosty lists them and stops; `--overwrite-dns` replaces them.
  It never touches other names or other types: mail (MX, DKIM, `send.`), TXT,
  verification records all stay.
- **The old records are kept.** What it replaced is saved in the live copy's config
  (type, content, proxied, TTL), so `unpublish` puts them back exactly. If the old
  server is still running, unpublishing is a full rollback.
- Records vhosty makes carry the comment `vhosty publish`, and it only ever removes
  records with that comment pointing at its own tunnel.
- With nothing replaced (a new subdomain), unpublishing just removes the records.

## Unpublish

`vhosty unpublish example.com`: the old DNS records back (or vhosty's removed), the
domain out of the public Caddy server, its worker stopped. The live copy, its
database and its preview name stay, so publishing again is quick. `--delete` also
removes the folder and drops the database, after a confirmation that names both
(`--yes` to skip it). With nothing left published, `cloudflared` stops; the tunnel
stays in Cloudflare, empty.

## What vhosty shows

- `vhosty published`: each domain, its live folder and dev site, the branch and
  commit it runs, staged or public, and its worker.
- `status`: a "public" line while anything is published.
- `doctor`: `cloudflared` running and connected, each domain's DNS pointing at the
  tunnel, the public server answering, `APP_DEBUG` off and `APP_ENV=production` on
  every live copy, workers running, and a live copy with uncommitted changes.

## Security

- **A hole in a public app** (an upload that runs code, say) reaches that app's data and
  keys, and the internet. Not your files, other sites, this machine's services, the LAN
  or the tailnet. See [Isolation](#isolation).
- `APP_DEBUG=false` is set, and `doctor` warns if it comes back.
- Public traffic only reaches `127.0.0.1:48081` through `cloudflared`. The
  machine's LAN and Tailscale addresses don't change.
- Cloudflare's own protections (WAF, bot fight, rate limiting, Access) apply as for
  any proxied site, set up in Cloudflare.

## Isolation

The first build ran live copies as you, which made publishing worse than a cheap VPS: a
hacked site there has the VPS, a hacked site here had everything. So nothing the public
can reach runs as you, and there's no option to have it otherwise.

| What | Runs as | Can reach |
|---|---|---|
| `vhosty-cloudflared` | `vhosty-tunnel` | Cloudflare, and the public's Caddy |
| `vhosty-web`, the public's Caddy | `vhosty-web` | nothing: it answers, and opens PHP's sockets |
| `vhosty-live-<name>`, `vhosty-queue-…`, `vhosty-schedule-…` | `vhs-<name>` | the internet over IPv4, and the site's own Redis and database server |
| deploys, `vhosty run` | `vhs-<name>` | the same; the code is writable |

They're systemd system units, as only root can start something as another user. All that
root installs is written first to `~/.vhosty/public`, by every rebuild. `public_sync` copies
it to `/etc/vhosty` and `/etc/systemd/system` when it differs, so a rebuild that changes
nothing public needs no password.

Three rules keep it that way:

1. **vhosty never runs a live copy's code as you or as root**, git included (a repo's
   config can name programs to run). Every command goes through `live_run`: `systemd-run`,
   as the site's user, in its sandbox. The `php` shim refuses to run in `/srv/vhosty`.
2. **Root never follows a path the site's user can change.** Root owns `/srv/vhosty/<domain>`
   and stops there; files go in through `live_run`.
3. **What the site can write is opened inside the sandbox** (`ReadWritePaths`), not mounted
   into it from outside (`BindPaths`). systemd resolves a mount's source outside the
   sandbox, so a site that replaced `storage` with a link to `/mnt` got `/mnt` at its next
   restart. Found in testing.

Why it is as it is:

- **An empty filesystem with a few things in it**, rather than a full one with some hidden
  (`ProtectHome` and so on): what nobody thought of is then out, not in.
- **Never a database on the Docker services.** The Docker services have MySQL's root and
  Postgres's superuser without a password, which is fine for dev on `127.0.0.1` and fatal
  here: a site let near one would have every database on it, whatever login it was given.
  Servers for live copies need no change to dev's.
- **A Postgres per site, but one MySQL for all** (per image). An idle MySQL takes some
  450 MB, a Postgres 40, so three MySQL sites would have cost 1.4 GB. What it gives up: a
  site can overload the server for the others, and a hole in MySQL is a way to their data.
  What keeps them apart on it:
  - a login per site with rights on its own database only. `_` is a wildcard in a grant,
    so it's escaped, and a domain with a `-` in it gets a hash in its database's name
    (`a-b.com` and `a.b.com` would otherwise share one)
  - root signs in from inside the container only, with a password no site has
  - at most 30 connections per site, and no host cache: with it, one site's broken
    connections would shut out all of them, as they come from the same address
  - dumps (`--copy-db`, `--import-db`, a restore) load as the site's login, with the
    client's own commands off, so one can't do more than the site could
  - the server is removed with the last site on it, and only once it's empty
- **A second Caddy.** Yours follows symbolic links, can read everything you can, and holds
  the DNS token. A live copy's private preview goes through the public one too.
- **nftables by user**, with a chain per site. systemd's `IPAddressDeny` repeats the private
  ranges, in case something flushes the tables, but can't tell one port on `127.0.0.1` from
  another. Every unit `Requires=` the firewall's, so without rules nothing runs.
- **IPv4 only**, for sites: devices at home have public IPv6 addresses, which no list of
  private ranges covers.
- **Code is read-only to the running site.** What it can write (`storage`) is reachable at
  `/storage`, so there the public's Caddy sends files and never runs them: an uploaded
  `shell.php` is a 404. Laravel's compiled views are PHP in `storage` too, and have to be,
  so a hole can still leave something behind: a hacked copy is replaced, not cleaned.
- **The code comes through `repo.git`**, a bare clone in `~/.vhosty/live/<domain>` that
  vhosty fetches into as you, and the live copy pulls from. The site never has your SSH
  keys, and the remote's address (which can hold a token) isn't in it.

What it doesn't do: the sites share this machine's kernel; a hacked site can still send out
its own data and keys, and use the internet connection; and Cloudflare's dashboard isn't
involved, so rate limits and such are still set up there.

Tried in a VM (Ubuntu 26.04, systemd 259), from a shell run through a published Laravel app
and again from its deploy script: your home folder, `sudo`, Docker's socket, the other live
copies, dev's databases, SSH, the LAN, the tailnet, a cloud's metadata address, links to all
of those from the folder it can write to, and writing to its own code. And after a reboot,
after `nftables` is restarted (which flushes every table), and with the firewall stopped.

## Out of scope for now

- macOS: `cloudflared` would run under launchd, the rest is the same. After Linux works.
- Logging in to the old server to pull files or databases.
- Zero-downtime deploys (release folders and a symlink).
  `deploy` runs in place, which takes a few seconds of mixed old and new code.
- Several machines publishing the same domain.
- The tailnet `share` command (Funnel, temporary links), on the `share-funnel` branch.

## To verify on the iMac

1. The tunnel, `cloudflared` and a test subdomain with no existing records, against
   a plain page.
2. The forged-`Host` test against a dev site, from outside the tailnet.
3. What PHP sees (address, `https`, host) and that Laravel builds the right links.
4. A real site, staged, then published on a subdomain, then `unpublish`.
5. A domain moving off Forge: `--overwrite-dns`, then `unpublish` restoring the
   Forge records, and the site answering from Forge again.
6. Reboot: `cloudflared`, workers and the scheduler come back.
