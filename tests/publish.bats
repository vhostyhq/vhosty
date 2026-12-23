#!/usr/bin/env bats
# vhosty publish: live copies of sites on public domains, through a Cloudflare
# Tunnel. Cloudflare's API is a fake curl that keeps DNS records in a file.

load helpers

# Found before vhosty_setup points HOME at a scratch folder
CADDY="${VHOSTY_TEST_CADDY:-$HOME/.vhosty/bin/caddy}"

setup() {
  case "$(uname -s)" in Darwin) skip "publishing is Linux-only for now" ;; esac
  command -v jq >/dev/null 2>&1 || skip "needs jq"
  vhosty_setup
  export VHOSTY_PUBLIC_PORT=18481 VHOSTY_PREVIEW_PORT=18482
  PUB="$VHOSTY_DIR/public"
  root_stubs
  # Cloudflare: zones example.com (z1) and other.dev (z2, another account), the
  # tunnel once created, and DNS records in $HOME/dns.jsonl
  stub curl '
args="$*"; echo "$args" >>"$HOME/curl.log"
body="${@: -1}"
ok() { printf "{\"success\":true,\"result\":%s}" "$1"; }
case "$args" in
  *" http://127.0.0.1:18481/"*) printf 200; exit 0 ;;
  *"zones?name=example.com"*) ok "[{\"id\":\"z1\",\"account\":{\"id\":\"a1\"}}]" ;;
  *"zones?name=other.dev"*) ok "[{\"id\":\"z2\",\"account\":{\"id\":\"a2\"}}]" ;;
  *"zones?name="*) ok "[]" ;;
  *"cfd_tunnel?name="*) if [ -f "$HOME/tunnel" ]; then ok "[{\"id\":\"t1\"}]"; else ok "[]"; fi ;;
  *"-X POST"*"/cfd_tunnel "*) touch "$HOME/tunnel"; ok "{\"id\":\"t1\"}" ;;
  *"cfd_tunnel/t1/token"*) ok "\"tok123\"" ;;
  *"cfd_tunnel/t1/configurations"*) ok "{}" ;;
  *"-X GET"*"dns_records?name="*)
    if [ -f "$HOME/list-fail" ]; then echo "{\"success\":false,\"errors\":[{\"message\":\"rate limited\"}]}"; exit 0; fi
    host="${args#*dns_records?name=}"; host="${host%%&*}"
    ok "$(jq -c -s --arg h "$host" "[.[] | select(.name == \$h)]" "$HOME/dns.jsonl" 2>/dev/null || echo "[]")" ;;
  *"-X POST"*"dns_records"*)
    if [ -f "$HOME/dns-fail" ]; then echo "{\"success\":false,\"errors\":[{\"message\":\"nope\"}]}"; exit 0; fi
    case "$body" in *cfargotunnel*) if [ -f "$HOME/cname-fail" ]; then echo "{\"success\":false,\"errors\":[{\"message\":\"nope\"}]}"; exit 0; fi ;; esac
    printf "%s\n" "$body" | jq -c --arg id "r$RANDOM$RANDOM" ". + {id: \$id}" >>"$HOME/dns.jsonl"; ok "{}" ;;
  *"-X DELETE"*"dns_records/"*)
    id="${args##*dns_records/}"; id="${id%% *}"
    jq -c --arg id "$id" "select(.id != \$id)" "$HOME/dns.jsonl" >"$HOME/dns.tmp"; mv "$HOME/dns.tmp" "$HOME/dns.jsonl"; ok "{}" ;;
  *) ok "{}" ;;
esac'
  printf 'CF_API_TOKEN=x\n' >"$VHOSTY_DIR/.env"
  mkdir -p "$VHOSTY_DIR/bin"
  printf '#!/bin/sh\necho "cloudflared version 2026.1.0"\n' >"$VHOSTY_DIR/bin/cloudflared"
  chmod +x "$VHOSTY_DIR/bin/cloudflared"
  : >"$HOME/dns.jsonl"
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
}

# What publishing does as root, without it: users are names in a file, and a
# "sandbox" is the command run in the live copy's folder. The real sandbox is
# only tested by hand, in a VM.
root_stubs() {
  : >"$HOME/users"; : >"$HOME/systemctl.log"
  stub sudo 'exec "$@"'
  stub useradd 'echo "${@: -1}" >>"$HOME/users"'
  stub userdel 'grep -vx -- "$1" "$HOME/users" >"$HOME/users.n"; mv "$HOME/users.n" "$HOME/users"'
  stub id 'case "${2:-}" in vhs-*|vhosty-*) grep -qx -- "$2" "$HOME/users"; exit ;; esac; exec /usr/bin/id "$@"'
  stub chown 'exit 0'
  stub pkill 'exit 0'
  stub nft 'echo "$*" >>"$HOME/nft.log"; [ ! -f "$HOME/nft-fail" ]'
  stub install 'args=(); while [ $# -gt 0 ]; do case "$1" in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac; done; exec /usr/bin/install "${args[@]}"'
  stub systemctl 'echo "$*" >>"$HOME/systemctl.log"
case "$*" in *"show -p ActiveState"*) [ -f "$HOME/down" ] && echo inactive || echo active ;; esac'
  stub systemd-run 'dir=""; from=""; echo "$*" >>"$HOME/run.log"
while [ $# -gt 0 ]; do
  case "$1" in
    --) shift; break ;;
    -p) case "$2" in
        WorkingDirectory=*) dir="${2#*=}" ;;
        BindReadOnlyPaths=*/repo.git:*) for b in ${2#*=}; do b="${b#-}"; case "$b" in
          *:/opt/vhosty/deploy.sh) from="${b%%:*}" ;;
          *:*) rm -rf "${b#*:}"; ln -sfn "${b%%:*}" "${b#*:}" ;; esac; done ;;
      esac; shift 2 ;;
    *) shift ;;
  esac
done
args=()
for a in "$@"; do a="${a//"\$\$"/"\$"}"; [ "$a" != /opt/vhosty/deploy.sh ] || a="$from"; args+=("$a"); done
cd "$dir" && exec "${args[@]}"'
}

teardown() {
  [ -z "${CADDY_PID:-}" ] || kill "$CADDY_PID" 2>/dev/null || true
}

# git_site NAME: a static site in the parked folder, committed and pushed to a
# bare "origin", plus a change that isn't committed
git_site() {
  static_site "$1"
  git init -q --bare -b main "$HOME/origin-$1.git"
  git -C "$PARKED/$1" init -q -b main
  git -C "$PARKED/$1" add -A
  git -C "$PARKED/$1" commit -qm first
  git -C "$PARKED/$1" remote add origin "$HOME/origin-$1.git"
  git -C "$PARKED/$1" push -q -u origin main 2>/dev/null
  git -C "$PARKED/$1" remote set-head origin main
  echo '<h1>not pushed</h1>' >"$PARKED/$1/index.html"
}

record() { # record NAME TYPE CONTENT [COMMENT]
  printf '{"id":"old%s","type":"%s","name":"%s","content":"%s","proxied":true,"ttl":1,"comment":%s}\n' \
    "$RANDOM" "$2" "$1" "$3" "$([ -n "${4:-}" ] && printf '"%s"' "$4" || echo null)" >>"$HOME/dns.jsonl"
}

@test "domains and their private names" {
  vh valid_domain example.com
  vh valid_domain blog.example.com
  refute vh valid_domain zackthe
  refute vh valid_domain 'Zack.dev'
  refute vh valid_domain 'a..dev'
  refute vh valid_domain '-a.dev'
  [ "$(vh live_name blog.example.com)" = "blog-example-com" ]
}

@test "--stage makes the live copy from what's pushed, and nothing public" {
  git_site portfolio
  run vh cmd_publish example.com portfolio --stage
  [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
  assert_contains "$output" "https://example-com.test.example"
  # The pushed commit, not the change that isn't committed
  grep -q '<h1>hi</h1>' "$HOME/srv/example.com/app/index.html"
  grep -q 'SITE_LIVE=example.com' "$VHOSTY_DIR/sites/example-com.conf"
  grep -q 'LIVE_STATE=staged' "$VHOSTY_DIR/live/example.com/live.conf"
  grep -q '^git pull --ff-only origin "$VHOSTY_BRANCH"' "$VHOSTY_DIR/live/example.com/deploy.sh"
  grep -q 'LIVE_DEPLOY_RESULT=ok' "$VHOSTY_DIR/live/example.com/live.conf"
  # The private preview goes through the public's Caddy, which has no name for it yet
  assert_contains "$(cat "$VHOSTY_DIR/Caddyfile")" "@site_example-com host example-com.test.example"
  assert_contains "$(cat "$VHOSTY_DIR/Caddyfile")" "reverse_proxy 127.0.0.1:18482"
  refute_contains "$(cat "$VHOSTY_DIR/Caddyfile")" "$HOME/srv/"
  assert_contains "$(cat "$PUB/etc/Caddyfile")" "http://example-com.test.example:18482 {"
  refute_contains "$(cat "$PUB/etc/Caddyfile")" "http://example.com:18481"
  [ ! -f "$PUB/units/vhosty-cloudflared.service" ]
  refute grep -q dns_records "$HOME/curl.log"
  refute grep -q cfd_tunnel "$HOME/curl.log"
}

@test "publishing a subdomain: a tunnel, a CNAME to it, and the public listener" {
  git_site portfolio
  run vh cmd_publish blog.example.com portfolio
  [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
  assert_contains "$output" "blog.example.com is public at https://blog.example.com"
  grep -q 'X POST .*accounts/a1/cfd_tunnel .*"config_src":"cloudflare"' "$HOME/curl.log"
  grep -q 'cfd_tunnel/t1/configurations .*"ingress":\[{"service":"http://127.0.0.1:18481"}\]' "$HOME/curl.log"
  [ "$(jq -r 'select(.name == "blog.example.com") | "\(.type) \(.content) \(.proxied) \(.comment)"' "$HOME/dns.jsonl")" = "CNAME t1.cfargotunnel.com true vhosty publish" ]
  # Not at a zone's apex: no www
  refute grep -q 'www.blog' "$HOME/dns.jsonl"
  # The tunnel's token is cloudflared's alone, not in the .env Caddy reads
  grep -qx 'TUNNEL_TOKEN=tok123' "$VHOSTY_DIR/tunnel.env"
  [ "$(stat -c %a "$VHOSTY_DIR/tunnel.env")" = 600 ]
  refute grep -q TUNNEL_TOKEN "$VHOSTY_DIR/.env"
  caddy="$(cat "$PUB/etc/Caddyfile")"
  assert_contains "$caddy" "http://blog.example.com:18481 {"
  assert_contains "$caddy" "servers 127.0.0.1:18481 {"
  assert_contains "$caddy" "respond \"vhosty: nothing is published at {host}\" 404"
  # Every public block listens on localhost only, whatever default_bind says
  [ "$(grep -c '^http://.*:1848[12] {' "$PUB/etc/Caddyfile")" = "$(grep -A1 '^http://.*:1848[12] {' "$PUB/etc/Caddyfile" | grep -c 'bind 127.0.0.1')" ]
  # Your own Caddy has no part in it, and the public's has no credentials
  refute_contains "$(cat "$VHOSTY_DIR/Caddyfile")" "18481"
  refute grep -rq CF_API_TOKEN "$PUB"
  grep -q 'LIVE_STATE=public' "$VHOSTY_DIR/live/blog.example.com/live.conf"
}

@test "a second domain reuses the tunnel" {
  git_site portfolio; git_site notes
  vh cmd_publish blog.example.com portfolio >/dev/null
  vh cmd_publish notes.example.com notes >/dev/null
  [ "$(grep -c 'X POST .*accounts/a1/cfd_tunnel ' "$HOME/curl.log")" = 1 ]
  [ "$(jq -s 'map(select(.content == "t1.cfargotunnel.com")) | length' "$HOME/dns.jsonl")" = 2 ]
}

@test "at a zone's apex, www is published too and redirects" {
  git_site portfolio
  vh cmd_publish example.com portfolio >/dev/null
  jq -e 'select(.name == "www.example.com" and .content == "t1.cfargotunnel.com")' "$HOME/dns.jsonl" >/dev/null
  assert_contains "$(cat "$PUB/etc/Caddyfile")" "redir https://example.com{uri} permanent"
}

@test "--no-www leaves www alone" {
  git_site portfolio
  record www.example.com CNAME example.com
  vh cmd_publish example.com portfolio --no-www >/dev/null
  [ "$(jq -r 'select(.name == "www.example.com") | .content' "$HOME/dns.jsonl")" = "example.com" ]
  refute_contains "$(cat "$PUB/etc/Caddyfile")" "www.example.com"
}

@test "records already there stop it, before anything changes" {
  git_site portfolio
  record example.com A 203.0.113.10
  record example.com MX mail.example
  run vh cmd_publish example.com portfolio
  [ "$status" -ne 0 ]
  assert_contains "$output" "example.com  A 203.0.113.10 (proxied)"
  assert_contains "$output" "--overwrite-dns"
  [ "$(jq -r 'select(.name == "example.com" and .type == "A") | .content' "$HOME/dns.jsonl")" = "203.0.113.10" ]
  refute grep -q 'cfargotunnel' "$HOME/dns.jsonl"
  # The live copy is made and staged: publishing again picks up from there
  grep -q 'LIVE_STATE=staged' "$VHOSTY_DIR/live/example.com/live.conf"
}

@test "--overwrite-dns saves what it replaces, and unpublish puts it back" {
  git_site portfolio
  record example.com A 203.0.113.10
  record www.example.com CNAME example.com
  record example.com MX mail.example
  record send.example.com CNAME mail.example.net
  vh cmd_publish example.com portfolio --overwrite-dns >/dev/null
  [ "$(jq -r 'select(.name == "example.com" and .type != "MX") | .content' "$HOME/dns.jsonl")" = "t1.cfargotunnel.com" ]
  [ "$(jq -r 'select(.name == "www.example.com") | .content' "$HOME/dns.jsonl")" = "t1.cfargotunnel.com" ]
  # Other types and other names are never touched
  jq -e 'select(.type == "MX")' "$HOME/dns.jsonl" >/dev/null
  jq -e 'select(.name == "send.example.com")' "$HOME/dns.jsonl" >/dev/null
  [ "$(wc -l <"$VHOSTY_DIR/live/example.com/dns-old")" = 2 ]

  run vh cmd_unpublish example.com
  [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
  [ "$(jq -r 'select(.name == "example.com" and .type == "A") | "\(.content) \(.proxied)"' "$HOME/dns.jsonl")" = "203.0.113.10 true" ]
  [ "$(jq -r 'select(.name == "www.example.com") | .content' "$HOME/dns.jsonl")" = "example.com" ]
  refute grep -q cfargotunnel "$HOME/dns.jsonl"
  [ ! -f "$VHOSTY_DIR/live/example.com/dns-old" ]
  grep -q 'LIVE_STATE=staged' "$VHOSTY_DIR/live/example.com/live.conf"
  refute_contains "$(cat "$PUB/etc/Caddyfile")" "http://example.com:18481"
  [ ! -f "$PUB/units/vhosty-cloudflared.service" ]
  # The live copy stays
  [ -d "$HOME/srv/example.com/app" ]
}

@test "a record that can't be put back stays saved, and says so" {
  git_site portfolio
  record example.com A 203.0.113.10
  vh cmd_publish example.com portfolio --overwrite-dns --no-www >/dev/null
  touch "$HOME/dns-fail"
  run vh cmd_unpublish example.com
  [ "$status" -ne 0 ]
  assert_contains "$output" "couldn't put back example.com A 203.0.113.10"
  grep -q 203.0.113.10 "$VHOSTY_DIR/live/example.com/dns-old"
}

@test "a domain in another account than the tunnel stops it" {
  git_site portfolio; git_site notes
  vh cmd_publish blog.example.com portfolio >/dev/null
  run vh cmd_publish other.dev notes
  [ "$status" -ne 0 ]
  assert_contains "$output" "another Cloudflare account"
}

@test "a domain the token can't see says which permission to add" {
  git_site portfolio
  run vh cmd_publish nowhere.example portfolio
  [ "$status" -ne 0 ]
  assert_contains "$output" "Zone → DNS → Edit"
}

@test "the public listener answers published domains, and 404s everything else (real Caddy)" {
  [ -x "$CADDY" ] || skip "no Caddy (set VHOSTY_TEST_CADDY)"
  git_site portfolio
  php_site escrow
  echo "SECRET=1" >"$PARKED/portfolio/.env"
  vh cmd_publish example.com portfolio >/dev/null
  # Push a .env into the live copy, to check dotfiles stay hidden
  echo "SECRET=1" >"$HOME/srv/example.com/app/.env"
  sed 's|admin "unix.*|admin off|' "$PUB/etc/Caddyfile" >"$HOME/public.Caddyfile"
  "$CADDY" run --config "$HOME/public.Caddyfile" --adapter caddyfile >"$HOME/caddy.log" 2>&1 &
  CADDY_PID=$!
  for _ in $(seq 1 50); do /usr/bin/curl -s -o /dev/null http://127.0.0.1:18481/ && break; sleep 0.1; done
  get() { /usr/bin/curl -s -w ' %{http_code}' -H "Host: $1" "http://127.0.0.1:18481${2:-/}"; }
  assert_contains "$(get example.com)" "<h1>hi</h1>"
  assert_contains "$(get example.com)" " 200"
  [ "$(get example.com /.env | awk '{print $NF}')" = 404 ]
  [ "$(/usr/bin/curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -H 'Host: www.example.com' 'http://127.0.0.1:18481/a?b=1')" = "301 https://example.com/a?b=1" ]
  # A dev site, its private preview, a port: none of them are here
  assert_contains "$(get escrow.test.example)" "nothing is published at escrow.test.example 404"
  assert_contains "$(get example-com.test.example)" " 404"
  assert_contains "$(get 5173.test.example)" " 404"
  # The private look at it is on the other port, and nothing else is
  preview() { /usr/bin/curl -s -w ' %{http_code}' -H "Host: $1" "http://127.0.0.1:18482/"; }
  assert_contains "$(preview example-com.test.example)" "<h1>hi</h1>"
  assert_contains "$(preview escrow.test.example)" " 404"
}

@test "a script in a folder the site can write to is never run (real Caddy)" {
  [ -x "$CADDY" ] || skip "no Caddy (set VHOSTY_TEST_CADDY)"
  app="$HOME/app"; mkdir -p "$app/storage/d" "$app/public/up.loads"
  ln -s ../storage "$app/public/storage"
  echo picture >"$app/storage/my.photo.jpg"; echo picture >"$app/public/up.loads/a.jpg"
  for f in storage/x.php storage/X.PHP storage/x.phtml storage/d/index.php public/up.loads/x.php public/index.php; do echo '<?php' >"$app/$f"; done
  { echo '{'; echo 'admin off'; echo 'auto_https off'; echo '}'; echo 'http://127.0.0.1:18481 {'
    vh public_php_block "$app" "$HOME/none.sock" "storage public/up.loads"
    echo '}'; } >"$HOME/w.Caddyfile"
  "$CADDY" run --config "$HOME/w.Caddyfile" --adapter caddyfile >"$HOME/caddy.log" 2>&1 &
  CADDY_PID=$!
  for _ in $(seq 1 50); do /usr/bin/curl -s -o /dev/null http://127.0.0.1:18481/ && break; sleep 0.1; done
  code() { /usr/bin/curl -s --path-as-is -o /dev/null -w '%{http_code}' "http://127.0.0.1:18481$1"; }
  [ "$(code /storage/my.photo.jpg)" = 200 ]
  [ "$(code /up.loads/a.jpg)" = 200 ]
  for u in /storage/x.php /storage/X.PHP /storage/x.php/a /storage/x.phtml /storage/d/index.php /up.loads/x.php /a/../storage/x.php //storage/x.php /%73torage/x.php; do
    [ "$(code "$u")" = 404 ] || { echo "$u: $(code "$u")" >&2; false; }
  done
  # Handed to the app's own index.php (no PHP here, so a 502)
  [ "$(code /)" = 502 ]
  [ "$(code /storage/not-there.jpg)" = 502 ]
  # So is a folder: the index.php in it isn't looked for
  [ "$(code /storage/d/)" = 502 ]
  grep -q 'try_files {path} /index.php' "$HOME/w.Caddyfile"
}

@test "a live copy's PHP is a service of its own, as its own user" {
  php_site app
  git -C "$PARKED/app" init -q -b main && git -C "$PARKED/app" add -A && git -C "$PARKED/app" commit -qm first
  site_conf app 'SITE_PATH=
SITE_INI="memory_limit=77M"'
  run vh cmd_publish example.com app --stage
  [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
  grep -qx vhs-example-com "$HOME/users"
  unit="$(cat "$PUB/units/vhosty-live-example-com.service")"
  assert_contains "$unit" "User=vhs-example-com"
  assert_contains "$unit" "Requires=vhosty-firewall.service"
  assert_contains "$unit" "TemporaryFileSystem=/:ro"
  assert_contains "$unit" "NoNewPrivileges=yes"
  assert_contains "$unit" "ReadOnlyPaths=$HOME/srv/example.com"
  # Opened in the sandbox, never mounted in: a mount follows links the site makes
  refute_contains "$unit" "BindPaths=$HOME/srv/example.com/"
  conf="$(cat "$PUB/etc/sites/example-com/bin/php-fpm.conf")"
  assert_contains "$conf" "listen = /run/vhosty/example-com/php.sock"
  assert_contains "$conf" "listen.acl_users = vhosty-web"
  assert_contains "$conf" "php_value[memory_limit] = 77M"
  assert_contains "$(cat "$PUB/etc/sites/example-com/bin/php")" "memory_limit=77M"
  assert_contains "$(cat "$PUB/etc/Caddyfile")" 'php_fastcgi "unix//run/vhosty/example-com/php.sock"'
  # dev's site still goes to dev's PHP, which has no pool for the live copy
  assert_contains "$(cat "$VHOSTY_DIR/Caddyfile")" "unix/$VHOSTY_DIR/run/site-app.sock"
  refute_contains "$(cat "$VHOSTY_DIR/php/8.4/php-fpm.conf")" "example-com"
  # No remote: the dev checkout's committed work
  grep -q "LIVE_REPO=$PARKED/app" "$VHOSTY_DIR/live/example.com/live.conf"
}

@test "the firewall: a chain per live copy, its own database's port and no other" {
  git_site portfolio; git_site notes
  vh cmd_publish example.com portfolio --stage >/dev/null
  vh cmd_publish notes.example.com notes --stage >/dev/null
  printf 'LIVE_DB_PORT=48100\nLIVE_REDIS_PORT=48101\n' >>"$VHOSTY_DIR/live/example.com/live.conf"
  vh write_configs
  fw="$(cat "$PUB/etc/firewall.nft")"
  assert_contains "$fw" 'meta skuid "vhs-example-com" goto site_example_com'
  assert_contains "$(sed -n '/chain site_example_com {/,/}$/p' "$PUB/etc/firewall.nft")" "proto-dst { 48100, 48101 } accept"
  refute_contains "$(sed -n '/chain site_notes_example_com {/,/^\t}/p' "$PUB/etc/firewall.nft")" "proto-dst"
  # With no database, systemd's own filter keeps it off localhost altogether
  assert_contains "$(LIVE=1 vh eval 'live_load notes.example.com; live_sandbox run')" "192.168.0.0/16 fc00::/7 fe80::/10 127.0.0.0/8"
  refute_contains "$(vh eval 'live_load example.com; live_sandbox run')" "127.0.0.0/8"
}

@test "public_sync installs what changed, and asks for nothing when nothing did" {
  git_site portfolio
  stub caddy 'exit 0'; cp "$HOME/stubs/caddy" "$VHOSTY_DIR/bin/caddy"
  mkdir -p "$HOME/sys-units"
  printf '# Generated by vhosty publish\n' >"$HOME/sys-units/vhosty-live-gone.service"
  echo '# mine' >"$HOME/sys-units/vhosty-mine.service"
  vh cmd_publish example.com portfolio >/dev/null
  run vh public_sync
  [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
  for f in Caddyfile firewall.nft resolv.conf tunnel.env stamp; do [ -f "$HOME/etc-vhosty/$f" ]; done
  [ "$(stat -c %a "$HOME/etc-vhosty/tunnel.env")" = 600 ]
  [ -x "$HOME/lib-vhosty/caddy" ] && [ -x "$HOME/lib-vhosty/cloudflared" ]
  grep -q -- "-c -f $PUB/etc/firewall.nft" "$HOME/nft.log"
  # Its own stale unit goes, yours doesn't
  [ ! -e "$HOME/sys-units/vhosty-live-gone.service" ]
  [ -e "$HOME/sys-units/vhosty-mine.service" ]
  stub sudo 'echo "asked for root" >&2; exit 1'
  run vh public_sync
  [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "$output" >&2; false; }
  # Something stopped: that's worth asking for
  touch "$HOME/down"
  run vh public_sync
  assert_contains "$output" "asked for root"
  rm "$HOME/down"
  # Firewall rules that don't load change nothing
  root_stubs
  printf 'vhosty-web\nvhosty-tunnel\n' >"$HOME/users"
  touch "$HOME/nft-fail"; echo '# more' >>"$PUB/etc/firewall.nft"
  run vh public_sync
  [ "$status" -ne 0 ]
  refute grep -q '# more' "$HOME/etc-vhosty/firewall.nft"
  rm "$HOME/nft-fail"
  # With the last live copy gone, all of it goes
  rm -rf "$PUB"
  vh public_sync
  [ ! -e "$HOME/etc-vhosty" ] && [ ! -e "$HOME/lib-vhosty" ]
  [ -z "$(ls "$HOME/sys-units" | grep -v mine || true)" ]
}

@test "a live copy an earlier vhosty made stops a rebuild, before anything changes" {
  git_site portfolio
  mkdir -p "$VHOSTY_DIR/live/example.com" "$HOME/Live/example.com"
  printf 'LIVE_DOMAIN=example.com\nLIVE_NAME=example-com\nLIVE_DIR=%s\nLIVE_STATE=public\n' "$HOME/Live/example.com" >"$VHOSTY_DIR/live/example.com/live.conf"
  echo old >"$VHOSTY_DIR/Caddyfile"
  for c in cmd_rebuild "cmd_unpublish example.com" "cmd_publish example.com"; do
    run vh $c
    [ "$status" -ne 0 ]
    assert_contains "$output" "published by an earlier vhosty"
  done
  [ "$(cat "$VHOSTY_DIR/Caddyfile")" = old ]
}

@test "what goes to systemd keeps its dollars, and php is the site's own" {
  git_site portfolio
  vh cmd_publish example.com portfolio --stage >/dev/null
  run vh cmd_run example.com sh -c 'x=a/b; echo "${x%/*} $((1+1))"'
  [ "$output" = "a 2" ]
  assert_contains "$(tail -1 "$HOME/run.log")" '-- /usr/bin/env -- sh -c x=a/b; echo "$${x%/*} $$((1+1))"'
  run vh cmd_run example.com sh -c 'exit 4'
  [ "$status" -eq 4 ]
}

@test "PHP refuses to run a live copy's code as you" {
  git_site portfolio
  vh cmd_publish example.com portfolio --stage >/dev/null
  chmod 755 "$HOME/srv/example.com/app"
  cd "$HOME/srv/example.com/app"
  run "$VHOSTY_DIR/bin/php" -v
  [ "$status" -ne 0 ]
  assert_contains "$output" "vhosty run example.com"
}

@test "a token in the repository's address stays out of what the site can read" {
  git_site portfolio
  vh cmd_publish example.com portfolio --stage >/dev/null
  refute grep -rqF "$HOME/origin-portfolio.git" "$VHOSTY_DIR/live/example.com/repo.git" "$HOME/srv/example.com/app/.git"
  [ "$(vh live_url_plain 'https://user:tok@github.com/a/b.git')" = "https://github.com/a/b.git" ]
}

@test "--writable takes folders inside the site, and nothing else" {
  git_site portfolio
  for w in /etc ../x 'a b' 'a/../b' 'x:y' public public/; do
    run vh cmd_publish example.com portfolio --stage --writable "$w"
    [ "$status" -ne 0 ]
    assert_contains "$output" "--writable"
  done
  vh cmd_publish example.com portfolio --stage --writable public/uploads >/dev/null
  assert_contains "$(vh eval 'live_load example.com; live_sandbox run')" "ReadWritePaths=-$HOME/srv/example.com/data -$HOME/srv/example.com/app/public/uploads"
}

@test "its own services: a database and Redis only it has the passwords of" {
  stub docker 'exit 1'; stub ss 'exit 0'
  vh eval 'live_load ""; LIVE_DOMAIN=example.com; LIVE_NAME=example-com; LIVE_DB_KIND=postgres; LIVE_DB_IMAGE=postgres:17; LIVE_DB_NAME=live_example_com; LIVE_DB_USER=live_example_com
    LIVE_DB_PORT="$(live_free_port)"; LIVE_REDIS_PORT="$(live_free_port)"; live_save example.com; live_services_write'
  dir="$VHOSTY_DIR/live/example.com/services"; c="$(cat "$dir/compose.yaml")"
  assert_contains "$c" 'ports: ["127.0.0.1:48100:5432"]'
  assert_contains "$c" 'ports: ["127.0.0.1:48101:6379"]'
  assert_contains "$c" 'POSTGRES_PASSWORD: ${DB_ROOT_PASSWORD}'
  assert_contains "$c" 'name: vhosty-live-example-com'
  [ "$(stat -c %a "$dir/.env")" = 600 ]
  [ "$(grep -cE '^(DB_ROOT|DB|REDIS)_PASSWORD=[0-9a-f]{64}$' "$dir/.env")" = 3 ]
  # The next live copy's ports are others, and passwords are made once
  [ "$(vh eval 'live_load ""; live_free_port')" = 48102 ]
  before="$(cat "$dir/.env")"
  vh eval 'live_load example.com; live_services_write'
  [ "$(cat "$dir/.env")" = "$before" ]
}

# docker, with a MySQL that says what it's asked: the SQL goes to ~/sql, and to
# ~/args what was run. `show databases` answers with ~/dbs
mysql_stub() {
  stub ss 'exit 0'
  stub docker 'echo "$*" >>"$HOME/args"
    case "$*" in
      *"show databases"*) printf "mysql\nsys\n"; cat "$HOME/dbs" 2>/dev/null ;;
      *" -e "*) ;;
      *" exec -T "*) cat >>"$HOME/sql" ;;
      *inspect*) echo true ;;
    esac; exit 0'
}
live_mysql_site() { # live_mysql_site DOMAIN DB
  vh eval 'live_load ""; LIVE_DOMAIN='"$1"'; LIVE_NAME="$(live_name '"$1"')"; LIVE_DB_KIND=mysql; LIVE_DB_IMAGE=mysql:8.4; LIVE_DB_NAME='"$2"'; LIVE_DB_USER='"$2"'
    live_mysql_up; LIVE_DB_PORT="$(worktree_env_get "$LIVE_MYSQL_DIR/mysql-8-4/.env" DB_PORT)"; live_save '"$1"'
    worktree_env_set "$LIVE_MYSQL_DIR/mysql-8-4/.env" DB_PASSWORD_'"$2"' "$(live_secret)"; live_mysql_login' >/dev/null
}

@test "live copies share a MySQL server, each with a login for its own database" {
  mysql_stub
  live_mysql_site one.dev live_one_dev; live_mysql_site two.dev live_two_dev
  dir="$VHOSTY_DIR/live-mysql/mysql-8-4"; c="$(cat "$dir/compose.yaml")"
  assert_contains "$c" 'name: vhosty-shared-mysql-8-4'
  assert_contains "$c" 'MYSQL_ROOT_HOST: "127.0.0.1"'
  [ "$(stat -c %a "$dir/.env")" = 600 ]
  [ "$(grep -cE '^DB_(ROOT_PASSWORD|PASSWORD_live_(one|two)_dev)=[0-9a-f]{64}$' "$dir/.env")" = 3 ]
  # _ is a wildcard in a grant
  grep -qF 'GRANT ALL PRIVILEGES ON `live\_one\_dev`.* TO '"'live_one_dev'@'%';" "$HOME/sql"
  [ "$(grep -c '^GRANT' "$HOME/sql")" = 2 ]
  refute grep -qE 'GRANT.*(\*\.\*|GRANT OPTION)' "$HOME/sql"
  # No password as an argument, where the process list shows it
  refute grep -qE '[0-9a-f]{64}' "$HOME/args"
  # One port, theirs alone: nothing else gets it
  [ "$(sed -n 's/^LIVE_DB_PORT=//p' "$VHOSTY_DIR"/live/*/live.conf | sort -u)" = 48100 ]
  [ "$(vh eval 'live_load ""; live_free_port')" = 48101 ]
}

@test "the shared MySQL server goes with the last live copy on it, and not before" {
  mysql_stub
  live_mysql_site one.dev live_one_dev; live_mysql_site two.dev live_two_dev
  dir="$VHOSTY_DIR/live-mysql/mysql-8-4"; echo live_two_dev >"$HOME/dbs"
  vh eval 'live_load one.dev; live_mysql_drop' >/dev/null
  grep -qF 'DROP DATABASE IF EXISTS `live_one_dev`;' "$HOME/sql"
  refute grep -qF 'DROP DATABASE IF EXISTS `live_two_dev`' "$HOME/sql"
  refute grep -q ' down ' "$HOME/args"
  refute grep -q DB_PASSWORD_live_one_dev "$dir/.env"
  grep -q DB_PASSWORD_live_two_dev "$dir/.env"
  rm -r "$VHOSTY_DIR/live/one.dev"
  # A database no record knows of keeps it
  echo mystery >"$HOME/dbs"
  vh eval 'live_load two.dev; live_mysql_drop' >/dev/null
  refute grep -q ' down ' "$HOME/args"
  : >"$HOME/dbs"
  vh eval 'live_load two.dev; live_mysql_drop' >/dev/null
  grep -q ' down --volumes' "$HOME/args"
  [ ! -e "$VHOSTY_DIR/live-mysql" ]
}

@test "a dump loads as the site's own login, without what only an admin may say" {
  mysql_stub
  live_mysql_site one.dev live_one_dev; : >"$HOME/sql"; : >"$HOME/args"
  printf '%s\n' 'SET @@SESSION.SQL_LOG_BIN= 0;' "SET @@GLOBAL.GTID_PURGED=/*!80000 '+'*/ 'a:1-5," "b:1-9';" \
    '/*!50013 DEFINER=`root`@`%` SQL SECURITY DEFINER */' '/*!50003 CREATE*/ /*!50017 DEFINER=`a b`@`localhost`*/ /*!50003 TRIGGER `t`' \
    '/*!50106 CREATE*/ /*!50117 DEFINER=`root`@`localhost`*/ /*!50106 EVENT `e`' 'CREATE DEFINER=`root`@`localhost` PROCEDURE `p`()' \
    "INSERT INTO \`x\` VALUES ('DEFINER=\`root\`@\`%\`');" >"$HOME/d.sql"
  vh eval 'live_load one.dev; live_db_load mysql' <"$HOME/d.sql"
  [ "$(sed 1d "$HOME/sql")" = '/*!50013  SQL SECURITY DEFINER */
/*!50003 CREATE*/ /*!50017 */ /*!50003 TRIGGER `t`
/*!50106 CREATE*/ /*!50117 */ /*!50106 EVENT `e`
CREATE  PROCEDURE `p`()
INSERT INTO `x` VALUES ('"'DEFINER=\`root\`@\`%\`'"');' ] || { cat "$HOME/sql" >&2; false; }
  assert_contains "$(cat "$HOME/args")" "--binary-mode"
  assert_contains "$(cat "$HOME/args")" "sh live_one_dev live_one_dev"
  refute grep -qE -- '-uroot|[0-9a-f]{64}' "$HOME/args"
}

@test "two domains never get the same database name" {
  names() { vh eval 'for d in a.b.com a-b.com '"$(printf 'x%.0s' $(seq 60))"'.com; do
    printf "DB_CONNECTION=mysql\n" >"$HOME/.env"; need_services() { :; }; worktree_db_service() { echo mysql; }; service_container() { echo c; }
    VHOSTY_SERVICES_DIR=x; live_db_plan "$d" "$HOME" 0 0; echo "$LP_NAME"; done'; }
  stub docker 'echo mysql:8.4'
  n="$(names)"
  [ "$(printf '%s\n' "$n" | sort -u | wc -l)" = 3 ] || { echo "$n" >&2; false; }
  [ "$(printf '%s\n' "$n" | awk 'length > 64' | wc -l)" = 0 ]
}

@test "public PHP is told https and the visitor's address" {
  php_site app
  git -C "$PARKED/app" init -q -b main && git -C "$PARKED/app" add -A && git -C "$PARKED/app" commit -qm first
  vh cmd_publish example.com app >/dev/null
  block="$(sed -n '/^http:\/\/example.com:18481 {/,/^}/p' "$PUB/etc/Caddyfile")"
  assert_contains "$block" "env HTTPS on"
  assert_contains "$block" "env REMOTE_ADDR {client_ip}"
  assert_contains "$block" "header_up X-Forwarded-For {client_ip}"
  assert_contains "$block" "header_up X-Forwarded-Proto https"
}

@test "the live .env is production, and dev's is only read" {
  mkdir -p "$HOME/dev" "$HOME/live"
  touch "$HOME/live/artisan"
  cat >"$HOME/dev/.env" <<'EOF'
APP_NAME=Portfolio
APP_ENV=local
APP_DEBUG=true
APP_KEY=base64:devkey
APP_URL=https://portfolio.test.example
SESSION_DOMAIN=.test.example
MAIL_MAILER=smtp
MAIL_HOST=127.0.0.1
MAIL_PORT=1025
STRIPE_KEY=pk_test_abc
EOF
  before="$(cat "$HOME/dev/.env")"
  run vh eval 'LIVE_DIR="$HOME/live"; LIVE_FROM=portfolio; LIVE_DOMAIN=example.com; LIVE_NAME=example-com; make_tmp e; live_env_setup "$HOME/dev" "$e"; live_env_warnings "$e"; cp -p "$e" "$HOME/live/.env"'
  [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
  env="$(cat "$HOME/live/.env")"
  assert_contains "$env" "APP_ENV=production"
  assert_contains "$env" "APP_DEBUG=false"
  assert_contains "$env" "APP_URL=https://example.com"
  assert_contains "$env" "REDIS_PREFIX=example-com-database-"
  assert_contains "$env" "SESSION_DOMAIN=null"
  refute_contains "$env" "base64:devkey"
  grep -qE "^APP_KEY='base64:[A-Za-z0-9+/]{43}='$" "$HOME/live/.env"
  [ "$(stat -c %a "$HOME/live/.env")" = 600 ]
  assert_contains "$output" "which a live copy can't reach"
  assert_contains "$output" "STRIPE_KEY"
  refute_contains "$output" "pk_test_abc"
  [ "$(cat "$HOME/dev/.env")" = "$before" ]
}

@test "the deploy script is written for what the site has" {
  mkdir -p "$HOME/live"
  touch "$HOME/live/artisan" "$HOME/live/composer.json" "$HOME/live/package-lock.json"
  echo '{"scripts":{"build":"vite build"}}' >"$HOME/live/package.json"
  vh eval 'live_load ""; LIVE_DOMAIN=example.com; LIVE_DIR="$HOME/live"; LIVE_REPO=x; mkdir -p "$(live_dir_conf example.com)"; live_write_script'
  s="$(cat "$VHOSTY_DIR/live/example.com/deploy.sh")"
  assert_contains "$s" 'git pull --ff-only origin "$VHOSTY_BRANCH"'
  assert_contains "$s" "composer install --no-dev"
  assert_contains "$s" "npm ci"
  assert_contains "$s" "npm run build"
  assert_contains "$s" "php artisan migrate --force"
  assert_contains "$s" "php artisan queue:restart"
  # An existing script is the user's: never rewritten
  echo "echo mine" >"$VHOSTY_DIR/live/example.com/deploy.sh"
  vh eval 'live_load ""; LIVE_DOMAIN=example.com; LIVE_DIR="$HOME/live"; LIVE_REPO=x; mkdir -p "$(live_dir_conf example.com)"; live_write_script'
  [ "$(cat "$VHOSTY_DIR/live/example.com/deploy.sh")" = "echo mine" ]
}

@test "deploy pulls what's pushed, and stops on uncommitted changes in the live copy" {
  git_site portfolio
  vh cmd_publish example.com portfolio --stage >/dev/null
  git -C "$PARKED/portfolio" commit -qam second
  git -C "$PARKED/portfolio" push -q 2>/dev/null
  run vh cmd_deploy example.com
  [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
  grep -q 'not pushed' "$HOME/srv/example.com/app/index.html"
  grep -q "LIVE_DEPLOY_COMMIT=$(git -C "$PARKED/portfolio" rev-parse --short HEAD)" "$VHOSTY_DIR/live/example.com/live.conf"
  echo 'hand fix' >"$HOME/srv/example.com/app/index.html"
  run vh cmd_deploy example.com
  [ "$status" -ne 0 ]
  assert_contains "$output" "aren't committed"
  run vh cmd_deploy example.com --force
  [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
}

@test "a failing deploy says which line, and is recorded" {
  git_site portfolio
  vh cmd_publish example.com portfolio --stage >/dev/null
  printf 'true\nfalse\ntrue\n' >"$VHOSTY_DIR/live/example.com/deploy.sh"
  run vh cmd_deploy example.com
  [ "$status" -ne 0 ]
  assert_contains "$output" "failed at line 2: false"
  grep -q 'LIVE_DEPLOY_RESULT=failed' "$VHOSTY_DIR/live/example.com/live.conf"
  grep -q 'failed at line 2' "$VHOSTY_DIR/logs/deploy-example.com.log"
  assert_contains "$(vh cmd_published)" "last deploy failed"
}

@test "the deploy script gets its variables, and runs in the live copy" {
  git_site portfolio
  vh cmd_publish example.com portfolio --stage >/dev/null
  echo 'echo "$PWD|$VHOSTY_DOMAIN|$VHOSTY_BRANCH|$VHOSTY_SITE|$VHOSTY_FIRST_DEPLOY"' >"$VHOSTY_DIR/live/example.com/deploy.sh"
  run vh cmd_deploy example.com
  assert_contains "$output" "$HOME/srv/example.com/app|example.com|main|example-com|0"
}

@test "publish on a staged copy makes it public; a different site there is refused" {
  git_site portfolio; git_site notes
  vh cmd_publish example.com portfolio --stage >/dev/null
  run vh cmd_publish example.com notes
  [ "$status" -ne 0 ]
  assert_contains "$output" "already the live copy of portfolio"
  run vh cmd_publish example.com
  [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
  grep -q 'LIVE_STATE=public' "$VHOSTY_DIR/live/example.com/live.conf"
}

@test "unpublish --delete removes the copy, its site and its record, after a yes" {
  git_site portfolio
  vh cmd_publish example.com portfolio >/dev/null
  run vh cmd_unpublish example.com --delete </dev/null
  [ "$status" -ne 0 ]
  assert_contains "$output" "--yes"
  # Off the internet already; the copy stays until there's a yes
  [ -d "$HOME/srv/example.com/app" ]
  run vh cmd_unpublish example.com --delete --yes
  [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
  [ ! -d "$HOME/srv/example.com/app" ]
  [ ! -f "$VHOSTY_DIR/sites/example-com.conf" ]
  [ ! -d "$VHOSTY_DIR/live/example.com" ]
  refute grep -q vhs- "$HOME/users"
  # dev is untouched
  [ -f "$PARKED/portfolio/index.html" ]
}

@test "a live copy can't be unlinked or pruned as if it were a link" {
  git_site portfolio
  vh cmd_publish example.com portfolio --stage >/dev/null
  run vh cmd_unlink example-com
  [ "$status" -ne 0 ]
  assert_contains "$output" "vhosty unpublish example.com"
  rm -rf "$HOME/srv/example.com/app"
  refute_contains "$(vh stale_sites)" "example-com"
}

@test "a dump that names its own database is refused before anything is made" {
  git_site portfolio
  printf 'CREATE DATABASE forge;\nUSE forge;\n' >"$HOME/dump.sql"
  run vh cmd_publish example.com portfolio --stage --import-db "$HOME/dump.sql"
  [ "$status" -ne 0 ]
  assert_contains "$output" "names a database"
  [ ! -e "$HOME/srv/example.com/app" ]
}

@test "a dev site on a database URL stops before anything is made" {
  git_site portfolio
  printf 'DB_CONNECTION=mysql\nDB_URL=mysql://u:p@db.example/app\n' >"$PARKED/portfolio/.env"
  run vh cmd_publish example.com portfolio --stage
  [ "$status" -ne 0 ]
  assert_contains "$output" "database URL"
  refute_contains "$output" "u:p"
  [ ! -e "$HOME/srv/example.com/app" ]
}

@test "sqlite: the live copy gets a file of its own" {
  git_site portfolio
  printf 'DB_CONNECTION=sqlite\n' >"$PARKED/portfolio/.env"
  run vh cmd_publish example.com portfolio --stage
  [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
  [ -f "$HOME/srv/example.com/data/database.sqlite" ]
  grep -q "^DB_DATABASE=$HOME/srv/example.com/data/database.sqlite" "$HOME/srv/example.com/app/.env"
  grep -q 'LIVE_DB_KIND=sqlite' "$VHOSTY_DIR/live/example.com/live.conf"
  # That record is what vhosty worktree remove goes by, as it can't read the live .env
  vh worktree_live_elsewhere "$HOME/srv/example.com/app" wt_x__portfolio
  run vh worktree_live_elsewhere "$HOME/srv/example.com/app" "$HOME/srv/example.com/data/database.sqlite"
  [ "$status" -eq 2 ]
}

@test "cloudflared and queue workers are services while something's public" {
  git_site portfolio
  [ -z "$(vh svc_all | grep cloudflared || true)" ]
  vh cmd_publish example.com portfolio >/dev/null
  assert_contains "$(vh svc_all)" "cloudflared"
  [ "$(vh unit_of cloudflared)" = "vhosty-cloudflared.service" ]
  [ "$(vh unit_of queue-example-com)" = "vhosty-queue-example-com.service" ]
  # A static site has no queue
  refute_contains "$(vh svc_all)" "queue-"
  vh cmd_unpublish example.com >/dev/null
  refute_contains "$(vh svc_all)" "cloudflared"
  # The Caddy that serves the copy stays, for the private look at it
  assert_contains "$(vh svc_all)" "web"
  # System services: asking is free, changing them takes root
  vh svc_stop web
  grep -qx 'stop vhosty-web.service' "$HOME/systemctl.log"
}

@test "macOS says it's Linux-only" {
  run mac cmd_publish example.com portfolio
  [ "$status" -ne 0 ]
  assert_contains "$output" "Linux-only"
}

@test "PHP or sites turned off: a public PHP copy answers 503, never its files, and unpublish still works" {
  php_site app
  touch "$PARKED/app/artisan"
  git -C "$PARKED/app" init -q -b main && git -C "$PARKED/app" add -A && git -C "$PARKED/app" commit -qm first
  vh cmd_publish blog.example.com app --stage >/dev/null 2>&1 || true
  echo true >"$VHOSTY_DIR/live/blog.example.com/deploy.sh"
  vh cmd_deploy blog.example.com >/dev/null
  vh cmd_publish blog.example.com >/dev/null
  write_config 'VHOSTY_SITES="off"'
  vh write_configs
  block="$(sed -n '/^http:\/\/blog.example.com:18481 {/,/^}/p' "$PUB/etc/Caddyfile")"
  assert_contains "$block" "respond \"This site is down for maintenance.\" 503"
  refute_contains "$block" "file_server"
  run vh cmd_unpublish blog.example.com
  [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
  refute grep -q cfargotunnel "$HOME/dns.jsonl"
}

@test "a publish that stops partway is undone by unpublish, and --delete waits for that" {
  git_site portfolio
  record example.com A 203.0.113.10
  touch "$HOME/cname-fail"
  run vh cmd_publish example.com portfolio --overwrite-dns --no-www
  [ "$status" -ne 0 ]
  refute jq -e 'select(.type == "A")' "$HOME/dns.jsonl"
  grep -q 'LIVE_STATE=publishing' "$VHOSTY_DIR/live/example.com/live.conf"
  # Not served while it's partway
  refute_contains "$(cat "$PUB/etc/Caddyfile")" "http://example.com:18481"
  run vh cmd_unpublish example.com --delete --yes
  [ "$status" -ne 0 ] || true
  rm -f "$HOME/cname-fail"
  # The record is back however that went, and --delete only goes ahead once it is
  [ "$(jq -r 'select(.type == "A") | .content' "$HOME/dns.jsonl")" = "203.0.113.10" ]
  [ ! -f "$VHOSTY_DIR/live/example.com/dns-old" ]
}

@test "--delete refuses while records wait to be put back" {
  git_site portfolio
  vh cmd_publish example.com portfolio --stage >/dev/null
  echo '{"type":"A","name":"example.com","content":"1.2.3.4","proxied":true,"ttl":1,"comment":null}' >"$VHOSTY_DIR/live/example.com/dns-old"
  run vh live_delete example.com 1
  [ "$status" -ne 0 ]
  assert_contains "$output" "still holds DNS records to put back"
  [ -d "$HOME/srv/example.com/app" ]
}

@test "a failed read of the records stops publish before anything changes, and unpublish doesn't claim success" {
  git_site portfolio
  record example.com A 203.0.113.10
  vh cmd_publish example.com portfolio --stage >/dev/null
  touch "$HOME/list-fail"
  run vh cmd_publish example.com
  [ "$status" -ne 0 ]
  assert_contains "$output" "rate limited"
  rm -f "$HOME/list-fail"
  [ "$(jq -r 'select(.type == "A") | .content' "$HOME/dns.jsonl")" = "203.0.113.10" ]
  refute grep -q cfargotunnel "$HOME/dns.jsonl"

  vh cmd_publish example.com --overwrite-dns >/dev/null
  touch "$HOME/list-fail"
  run vh cmd_unpublish example.com
  [ "$status" -ne 0 ]
  refute_contains "$output" "no longer public"
  grep -q 'LIVE_STATE=public' "$VHOSTY_DIR/live/example.com/live.conf"
}

@test "putting records back picks up where a failure stopped, without duplicates" {
  git_site portfolio
  record example.com A 203.0.113.10
  record www.example.com CNAME example.com
  vh cmd_publish example.com portfolio --overwrite-dns >/dev/null
  # As if an earlier unpublish put the first record back, then failed on the second
  head -1 "$VHOSTY_DIR/live/example.com/dns-old" | jq -c '. + {id: "back1"}' >>"$HOME/dns.jsonl"
  run vh cmd_unpublish example.com
  [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
  [ "$(jq -s 'map(select(.type == "A")) | length' "$HOME/dns.jsonl")" = 1 ]
  [ "$(jq -s 'map(select(.name == "www.example.com")) | length' "$HOME/dns.jsonl")" = 1 ]
  [ ! -f "$VHOSTY_DIR/live/example.com/dns-old" ]
}

@test "changing www on a public domain is refused, and unpublish clears a www of ours anyway" {
  git_site portfolio
  vh cmd_publish example.com portfolio >/dev/null
  run vh cmd_publish example.com --no-www
  [ "$status" -ne 0 ]
  assert_contains "$output" "vhosty unpublish example.com"
  vh cmd_unpublish example.com >/dev/null
  refute grep -q cfargotunnel "$HOME/dns.jsonl"
}

@test "www.<apex> and the apex's own www can't both be published" {
  git_site portfolio; git_site notes
  vh cmd_publish example.com portfolio >/dev/null
  run vh cmd_publish www.example.com notes
  [ "$status" -ne 0 ]
  assert_contains "$output" "publishes www.example.com already"
}

@test "an apex whose www is a live copy of its own leaves www alone" {
  git_site portfolio; git_site notes
  vh cmd_publish www.example.com notes >/dev/null
  vh cmd_publish example.com portfolio >/dev/null
  grep -q 'LIVE_WWW=no' "$VHOSTY_DIR/live/example.com/live.conf"
  [ "$(grep -c '^http://www.example.com:18481 {' "$PUB/etc/Caddyfile")" = 1 ]
  # Unpublishing the apex leaves www's own record alone
  vh cmd_unpublish example.com >/dev/null
  jq -e 'select(.name == "www.example.com" and .content == "t1.cfargotunnel.com")' "$HOME/dns.jsonl" >/dev/null
}

@test "a queue worker only when the app has a real queue, its own default included" {
  mkdir -p "$HOME/app/config"
  touch "$HOME/app/artisan"
  echo 'APP_ENV=production' >"$HOME/app/.env"
  echo "'default' => env('QUEUE_CONNECTION', 'database')," >"$HOME/app/config/queue.php"
  vh live_has_queue "$HOME/app"
  echo "'default' => env('QUEUE_CONNECTION', 'sync')," >"$HOME/app/config/queue.php"
  refute vh live_has_queue "$HOME/app"
  echo 'QUEUE_CONNECTION=redis' >>"$HOME/app/.env"
  vh live_has_queue "$HOME/app"
}

@test "the tunnel's token is fetched again for another tunnel" {
  git_site portfolio
  printf 'VHOSTY_TUNNEL_ID=old\nTUNNEL_TOKEN=stale\n' >"$VHOSTY_DIR/tunnel.env"
  vh cmd_publish blog.example.com portfolio >/dev/null
  grep -qx 'VHOSTY_TUNNEL_ID=t1' "$VHOSTY_DIR/tunnel.env"
  grep -qx 'TUNNEL_TOKEN=tok123' "$VHOSTY_DIR/tunnel.env"
}
