#!/usr/bin/env bash
# Drives the listing page in a headless browser, on a temporary folder: browser-check.ts says what it checks.
# Needs Google Chrome or Chromium, and bun. A failure prints the seed that repeats its random choices.
set -euo pipefail
cd "$(dirname "$0")/.."

seed=${1:-$RANDOM}
[[ $seed =~ ^[0-9]+$ ]] || { echo "usage: $0 [seed]" >&2; exit 2; }
# Chrome first. GitHub's ubuntu-24.04 has both, but Ubuntu's AppArmor lets only Chrome's install path start a sandbox.
browser=$(type -P google-chrome || type -P chromium) ||
  { echo "browser-check needs a browser: neither google-chrome nor chromium is on PATH" >&2; exit 1; }

tmp=$(mktemp -d)
on_exit() {
  local status=$?
  trap '' INT TERM HUP
  if grep -A 15 '\[error\]' "$tmp/server.log" >"$tmp/errors" 2>/dev/null; then
    echo "FAIL: the server logged errors:" >&2
    head -n 60 "$tmp/errors" >&2
    [ "$status" != 0 ] || status=1
  fi
  # shellcheck disable=SC2046
  kill $(jobs -p) 2>/dev/null || true
  for _ in $(seq 50); do
    [ -n "$(jobs -pr)" ] || break
    sleep 0.1
  done
  # shellcheck disable=SC2046
  kill -KILL $(jobs -pr) 2>/dev/null || true
  wait
  rm -rf "$tmp"
  exit "$status"
}
trap on_exit EXIT
# Everything slow runs in the background with a wait, because bash runs a trap only between foreground commands.
trap 'exit 130' INT TERM HUP

wait_for_port() {
  local name=$1 pid=$2 file=$3
  for _ in $(seq 600); do
    [ ! -s "$file" ] || return 0
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  echo "FAIL: the $name did not start:" >&2
  tail -n 40 "$tmp/$name.log" >&2
  exit 1
}

# The test config reads no SLIMSERVE_ variable and has no code reloader or asset watcher.
export MIX_ENV=test
mix 'do' assets.setup + assets.build &
wait $!
# `mix assets.deploy` leaves these. The server would send them in place of the files just built.
rm -f priv/static/assets/{js/app.js,css/app.css}.gz

# Not before the build, which takes Mix's build lock in the usual TMPDIR. The app's thumbnail cache goes here.
export TMPDIR=$tmp
export WRITE_PASSWORD=browser-check
mkdir "$tmp/root"
mix run --no-compile --no-start --no-halt -e '
  Logger.configure(level: :warning)
  tmp = System.fetch_env!("TMPDIR")
  endpoint = Application.fetch_env!(:slimserve, SlimServeWeb.Endpoint)
  endpoint = Keyword.merge(endpoint, server: true, http: [ip: {127, 0, 0, 1}, port: 0])
  Application.put_env(:slimserve, SlimServeWeb.Endpoint, endpoint)
  Application.put_env(:slimserve, :root, Path.join(tmp, "root"))
  Application.put_env(:slimserve, :write_password, System.fetch_env!("WRITE_PASSWORD"))
  {:ok, _apps} = Application.ensure_all_started(:slimserve)
  {:ok, {_ip, port}} = SlimServeWeb.Endpoint.server_info(:http)
  File.write!(Path.join(tmp, "port"), "#{port}")
' >"$tmp/server.log" 2>&1 &
wait_for_port server $! "$tmp/port"

# HOME moves because the browser writes a crash-report setting outside its profile, and Arch's chromium reads the
# user's own flags there. The session bus is off because through it the browser unlocks the user's keyring, and has
# systemd move it out of the cgroup this script runs in, past any memory limit there.
HOME=$tmp XDG_CONFIG_HOME=$tmp DBUS_SESSION_BUS_ADDRESS=disabled: \
  "$browser" --headless --no-first-run --remote-debugging-port=0 \
  --user-data-dir="$tmp/profile" about:blank >"$tmp/browser.log" 2>&1 &
wait_for_port browser $! "$tmp/profile/DevToolsActivePort"

limit=180
timeout "$limit" bun scripts/browser-check.ts \
  "$(cat "$tmp/port")" "$(head -n 1 "$tmp/profile/DevToolsActivePort")" "$tmp/root" "$seed" &
wait $! || {
  status=$?
  [ "$status" != 124 ] || echo "FAIL: the check did not end within $limit s. Repeat it with: $0 $seed" >&2
  exit "$status"
}
