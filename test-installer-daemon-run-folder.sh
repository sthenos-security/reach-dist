#!/usr/bin/env bash
# The installer finds the daemon by its pid file in ~/.reachable/run, where the product has kept it since 2026-12-04.
#
# History: 2026-12 (after-release run 51064083894, G15) install.sh looked only in the old platform runtime folders,
# printed "no running Reachable daemon found" while one ran, and a terminal --update then failed. This test sources the
# real install.sh and stops REAL stand-in processes, in a temporary HOME.
# INSTALL_SH=<file> runs it against another install.sh (to see it fail on an old one).
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_SH="${INSTALL_SH:-$ROOT_DIR/install.sh}"
WORK="$(mktemp -d)"
daemon="" other=""
cleanup() {
  local p
  for p in $daemon $other; do kill -KILL "$p" 2>/dev/null || true; done
  rm -rf "$WORK"
}
trap cleanup EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }

export HOME="$WORK/home"
export XDG_RUNTIME_DIR="$WORK/xdg"   # empty: nothing is found through the old folders
PIDFILE="$HOME/.reachable/run/reach-vibe.pid"
mkdir -p "$HOME/.reachable/run" "$HOME/.reachable/venv/bin" "$XDG_RUNTIME_DIR" "$WORK/app"

# The old folders outside HOME are shared with the machine: with a pid file there, the stop could reach a real daemon.
uid="$(id -u)"
for f in "/run/user/$uid" "/tmp/runtime-$uid"; do
  for name in reach-vibe reach-agent; do
    [[ ! -e "$f/$name/$name.pid" ]] || fail "$f/$name/$name.pid exists: this machine has a real daemon, not touching it"
  done
done

stop() {
  REACHABLE_INSTALLER_SOURCE_ONLY=1 REACHABLE_DAEMON_STOP_TERM_SECONDS=3 INSTALL_SH="$INSTALL_SH" \
    bash -c 'source "$INSTALL_SH"; stop_managed_daemon; echo returned-from-stop' 2>&1
}

# A stand-in python: it runs until SIGTERM, whatever its arguments are.
cat > "$HOME/.reachable/venv/bin/python" <<'EOS'
#!/bin/sh
trap 'exit 0' TERM
while :; do sleep 0.1; done
EOS
cp "$HOME/.reachable/venv/bin/python" "$WORK/other-program"
chmod +x "$HOME/.reachable/venv/bin/python" "$WORK/other-program"

# 1. A pid file there whose pid belongs to an unrelated program: that program gets no signal.
"$WORK/other-program" >/dev/null 2>&1 & other=$!
echo "$other" > "$PIDFILE"
sleep 0.5
out="$(stop)" || fail "a stale pid file halted the installer: $out"
sleep 0.5
kill -0 "$other" 2>/dev/null || fail "an unrelated program was signalled"
grep -q 'no running Reachable daemon found' <<<"$out" || fail "stale pid file: wrong message: $out"
echo "PASS an unrelated program named by ~/.reachable/run/reach-vibe.pid is not signalled"

# 2. The daemon, with the command line it really has, is found and stopped; the unrelated program still runs.
"$HOME/.reachable/venv/bin/python" -I -m reach_agent -v _daemon --repo "$WORK/app" >/dev/null 2>&1 & daemon=$!
echo "$daemon" > "$PIDFILE"
sleep 0.5
kill -0 "$daemon" 2>/dev/null || fail "the stand-in daemon did not start"
out="$(stop)" || fail "stopping the daemon failed: $out"
grep -q "stopping the Reachable daemon (pid $daemon)" <<<"$out" || fail "the daemon in ~/.reachable/run was not found: $out"
kill -0 "$daemon" 2>/dev/null && fail "the daemon is still running after the stop"
grep -q returned-from-stop <<<"$out" || fail "the installer did not continue: $out"
kill -0 "$other" 2>/dev/null || fail "an unrelated program was signalled"
echo "PASS the daemon named by ~/.reachable/run/reach-vibe.pid is found and stopped"
echo "OK"
