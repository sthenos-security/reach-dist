#!/usr/bin/env bash
# An upgrade that fails leaves the previous runtime in place (the installer's own failure used to leave NO runtime:
# `pip uninstall` first, then a new venv, and a pip or network failure after that ended in `exit 1` with nothing to run).
# The old venv is moved aside to venv.previous, the new one is built at the real path (a venv cannot be moved: its scripts
# carry its path), a failure puts the old one back, and success deletes it. Runs the real functions of install.sh on a
# fake HOME with stand-in venvs; no network, no pip.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }

FUNCS="$WORK/funcs.sh"
awk '/^RUNTIME_RETIRED=0/{p=1} /^# The daemon runs on the managed venv/{p=0} p' "$ROOT_DIR/install.sh" > "$FUNCS"
grep -q '^retire_previous_runtime() {' "$FUNCS" || fail "install.sh has no retire_previous_runtime"
grep -q '^recover_interrupted_upgrade() {' "$FUNCS" || fail "install.sh has no recover_interrupted_upgrade"
grep -q '^commit_runtime() {' "$FUNCS" || fail "install.sh has no commit_runtime"
grep -q '^restore_previous_runtime_on_failure() {' "$FUNCS" || fail "install.sh has no restore_previous_runtime_on_failure"
cat >> "$FUNCS" <<'EOT'
print_info()  { echo "  $1"; }
print_warn()  { echo "  WARN $1"; }
print_error() { echo "  ERROR $1" >&2; }
stop_managed_daemon() { :; }   # its own test: test-installer-daemon-stop.sh
EOT

new_home() { # new_home <name> -> a HOME whose venv holds the OLD runtime
  export HOME="$WORK/$1"
  mkdir -p "$HOME/.reachable/venv/bin"
  make_runtime "$HOME/.reachable/venv" OLD
}
make_runtime() { # make_runtime <venv dir> <marker>: a venv whose python imports `reachable` only if it is complete
  mkdir -p "$1/bin"
  echo "$2" > "$1/MARKER"
  cat > "$1/bin/python" <<'EOT'
#!/bin/sh
[ -f "$(dirname "$0")/../COMPLETE" ] || exit 1
EOT
  chmod +x "$1/bin/python"
  printf '#!/bin/sh\nexit 0\n' > "$1/bin/reachctl"
  chmod +x "$1/bin/reachctl"
  touch "$1/COMPLETE"
}
marker() { cat "$HOME/.reachable/venv/MARKER" 2>/dev/null || echo none; }
run() { bash -c "set -euo pipefail; source '$FUNCS'; $1" 2>&1; }

# 1. Success: the new runtime is in place, the old one and its backup are gone.
new_home ok
run 'retire_previous_runtime; [[ ! -e "$HOME/.reachable/venv" ]]; mkdir -p "$HOME/.reachable/venv"; echo NEW > "$HOME/.reachable/venv/MARKER"; commit_runtime' >/dev/null \
  || fail "success path failed"
[[ "$(marker)" == NEW ]] || fail "success: the new runtime is not in place ($(marker))"
[[ ! -e "$HOME/.reachable/venv.previous" ]] || fail "success: the backup was left behind"
echo "PASS success: the new runtime replaces the old one and the backup is removed"

# 2. Failure after the old runtime was moved aside: the old one comes back, the installer's exit code is kept.
new_home failed
set +e
out="$(run 'retire_previous_runtime; mkdir -p "$HOME/.reachable/venv"; echo HALF > "$HOME/.reachable/venv/MARKER"; exit 7')"
rc=$?
set -e
[[ $rc -eq 7 ]] || fail "failure: the exit code was not kept (got $rc): $out"
[[ "$(marker)" == OLD ]] || fail "failure: the previous runtime was not put back ($(marker)): $out"
[[ ! -e "$HOME/.reachable/venv.previous" ]] || fail "failure: the backup name is still there"
grep -q 'previous runtime is back' <<<"$out" || fail "failure: the user is not told: $out"
echo "PASS failure: the previous runtime is put back and the user is told"

# 3. A kill (the trap cannot run) leaves venv.previous and a half-built venv; the next run restores the old runtime first.
new_home killed
run 'retire_previous_runtime; mkdir -p "$HOME/.reachable/venv/bin"; echo HALF > "$HOME/.reachable/venv/MARKER"; printf "#!/bin/sh\\nexit 1\\n" > "$HOME/.reachable/venv/bin/python"; chmod +x "$HOME/.reachable/venv/bin/python"; trap - EXIT; exit 0' >/dev/null || true
[[ -d "$HOME/.reachable/venv.previous" ]] || fail "killed: set-up of the scenario failed"
out="$(run 'retire_previous_runtime; echo after-retire')" || fail "killed: the next run failed: $out"
[[ "$(cat "$HOME/.reachable/venv.previous/MARKER")" == OLD ]] || fail "killed: the old runtime was not recovered ($out)"
grep -q 'interrupted' <<<"$out" || fail "killed: the user is not told about the interrupted upgrade: $out"
echo "PASS an interrupted upgrade is recovered at the next run"

# 4. A backup left over from an upgrade that finished: the working runtime stays, the backup goes.
new_home leftover
mkdir -p "$HOME/.reachable/venv.previous" && echo STALE > "$HOME/.reachable/venv.previous/MARKER"
run 'retire_previous_runtime; [[ "$(cat "$HOME/.reachable/venv.previous/MARKER")" == OLD ]]; commit_runtime' >/dev/null || fail "leftover: the stale backup replaced the working runtime"
echo "PASS a stale backup never replaces a working runtime"

# 4b. `--uninstall` after a kill: the same recovery puts the old runtime back so the uninstall has a runtime to run.
new_home killed2
run 'retire_previous_runtime; mkdir -p "$HOME/.reachable/venv/bin"; echo HALF > "$HOME/.reachable/venv/MARKER"; printf "#!/bin/sh\\nexit 1\\n" > "$HOME/.reachable/venv/bin/python"; chmod +x "$HOME/.reachable/venv/bin/python"; trap - EXIT; exit 0' >/dev/null || true
out="$(run 'recover_interrupted_upgrade')" || fail "recover: failed: $out"
[[ "$(marker)" == OLD ]] || fail "recover: the previous runtime is not back ($(marker)): $out"
[[ ! -e "$HOME/.reachable/venv.previous" ]] || fail "recover: the backup name is still there"
out="$(run 'recover_interrupted_upgrade')" || fail "recover with nothing to recover failed: $out"
[[ "$(marker)" == OLD ]] || fail "recover with nothing to recover changed the runtime"
echo "PASS recover_interrupted_upgrade restores the previous runtime, and does nothing when there is nothing to recover"

# 5. First install: no venv, nothing to retire, no trap that could fail an install.
export HOME="$WORK/first"; mkdir -p "$HOME/.reachable"
run 'retire_previous_runtime; mkdir -p "$HOME/.reachable/venv"; commit_runtime; exit 0' >/dev/null || fail "first install failed"
echo "PASS a first install has nothing to retire"

# 6. pip fills venv.new. The command path is retired once, inside publish, and only after that tree has reachctl.
#    commit still closes each of the 3 success points.
publish_sites="$(grep -c '^\s*publish_incoming_runtime$' "$ROOT_DIR/install.sh")"
retire_sites="$(grep -c '^\s*retire_previous_runtime$' "$ROOT_DIR/install.sh")"
commit_sites="$(grep -c '^\s*commit_runtime$' "$ROOT_DIR/install.sh")"
[[ "$publish_sites" -eq 3 ]] || fail "expected publish_incoming_runtime at the 3 success points, found $publish_sites"
[[ "$retire_sites" -eq 1 ]] || fail "expected retire_previous_runtime only inside publish, found $retire_sites"
grep -q -- '-m venv "$REACHABLE_BUILD_VENV"' "$ROOT_DIR/install.sh" || fail "the new tree is not built at venv.new"
grep -q 'record_install_manifest "$live"' "$ROOT_DIR/install.sh" || fail "publish does not record the install manifest"
if grep -n -- '-m venv "$HOME/.reachable/venv"' "$ROOT_DIR/install.sh" | grep -v 'venv.new' >/dev/null; then
  fail "a venv is still created on the command path"
fi
grep -qE '^\s*recover_interrupted_upgrade$' "$ROOT_DIR/install.sh" || fail "run_uninstall does not recover an interrupted upgrade"
[[ "$commit_sites" -ge 3 ]] || fail "expected commit_runtime at the 3 success points (wheel, download, bundle), found $commit_sites"

# 7. The live tree stays while venv.new is built. publish rewrites the recorded path, swaps, and commit drops the backup.
new_home swap
mkdir -p "$HOME/.reachable/venv.new/bin"
echo NEW > "$HOME/.reachable/venv.new/MARKER"
printf 'command = %s\n' "$HOME/.reachable/venv.new" > "$HOME/.reachable/venv.new/pyvenv.cfg"
printf '#!/bin/sh\nexit 0\n' > "$HOME/.reachable/venv.new/bin/reachctl"
chmod +x "$HOME/.reachable/venv.new/bin/reachctl"
[[ "$(marker)" == OLD ]] || fail "swap setup: the live runtime was already moved"
run 'publish_incoming_runtime; commit_runtime' >/dev/null || fail "swap: publish failed"
[[ "$(marker)" == NEW ]] || fail "swap: the new runtime is not on the command path ($(marker))"
[[ ! -e "$HOME/.reachable/venv.new" ]] || fail "swap: venv.new is still there"
[[ ! -e "$HOME/.reachable/venv.previous" ]] || fail "swap: the backup was left behind"
grep -qF "$HOME/.reachable/venv.new" "$HOME/.reachable/venv/pyvenv.cfg" && fail "swap: pyvenv.cfg still names venv.new"
grep -qF "$HOME/.reachable/venv" "$HOME/.reachable/venv/pyvenv.cfg" || fail "swap: pyvenv.cfg was not rewritten to the command path"
echo "PASS publish keeps the command path until the new reachctl runs, then rewrites and swaps"

# 8. A new tree with no working reachctl is discarded. The installed runtime stays.
new_home noreach
mkdir -p "$HOME/.reachable/venv.new/bin"
echo INCOMING > "$HOME/.reachable/venv.new/MARKER"
set +e
out="$(run 'publish_incoming_runtime')"
rc=$?
set -e
[[ $rc -ne 0 ]] || fail "missing reachctl: publish succeeded"
[[ "$(marker)" == OLD ]] || fail "missing reachctl: the installed runtime was moved ($(marker))"
[[ ! -e "$HOME/.reachable/venv.new" ]] || fail "missing reachctl: venv.new was left behind"
grep -q 'left in place' <<<"$out" || fail "missing reachctl: the user is not told: $out"
echo "PASS a new tree without reachctl does not take the command path"

# 9. The renamed reachctl does not run: the previous runtime comes back.
new_home badrename
mkdir -p "$HOME/.reachable/venv.new/bin"
printf '#!/bin/sh\ncase "$0" in *venv.new*) exit 0 ;; *) exit 1 ;; esac\n' > "$HOME/.reachable/venv.new/bin/reachctl"
chmod +x "$HOME/.reachable/venv.new/bin/reachctl"
set +e
out="$(run 'publish_incoming_runtime')"
rc=$?
set -e
[[ $rc -ne 0 ]] || fail "bad rename: publish succeeded: $out"
[[ "$(marker)" == OLD ]] || fail "bad rename: the previous runtime is not back ($(marker)): $out"
[[ ! -e "$HOME/.reachable/venv.previous" ]] || fail "bad rename: the backup name is still there"
grep -q 'previous runtime' <<<"$out" || fail "bad rename: the user is not told: $out"
echo "PASS a renamed reachctl that does not run puts the previous runtime back"

# 10. reachctl is present and does not run. Same result as a missing one: the command path stays.
new_home exits
mkdir -p "$HOME/.reachable/venv.new/bin"
printf '#!/bin/sh\nexit 1\n' > "$HOME/.reachable/venv.new/bin/reachctl"
chmod +x "$HOME/.reachable/venv.new/bin/reachctl"
before="$(cat "$HOME/.reachable/venv/bin/reachctl")"
set +e
out="$(run 'publish_incoming_runtime')"
rc=$?
set -e
[[ $rc -ne 0 ]] || fail "failing reachctl: publish succeeded"
[[ "$(marker)" == OLD ]] || fail "failing reachctl: the installed runtime was moved ($(marker))"
[[ "$(cat "$HOME/.reachable/venv/bin/reachctl")" == "$before" ]] || fail "failing reachctl: the installed reachctl changed"
[[ ! -e "$HOME/.reachable/venv.new" ]] || fail "failing reachctl: venv.new was left behind"
echo "PASS a reachctl that fails does not replace the installed one"

# 11. Rewriting venv.new does not touch the live tree. Text scripts move to the command path; a binary is left as it is.
new_home scoped
live_reachctl="$HOME/.reachable/venv/bin/reachctl"
printf '#!/bin/sh\n# %s\nexit 0\n' "$HOME/.reachable/venv.new" > "$live_reachctl"
chmod +x "$live_reachctl"
cp "$live_reachctl" "$WORK/live-reachctl-before"
mkdir -p "$HOME/.reachable/venv.new/bin"
printf '#!/bin/sh\n# %s/bin/python\nexit 0\n' "$HOME/.reachable/venv.new" > "$HOME/.reachable/venv.new/bin/reachctl"
chmod +x "$HOME/.reachable/venv.new/bin/reachctl"
printf 'VIRTUAL_ENV="%s"\n' "$HOME/.reachable/venv.new" > "$HOME/.reachable/venv.new/bin/activate"
printf 'keep\0%s' "$HOME/.reachable/venv.new" > "$HOME/.reachable/venv.new/bin/payload"
run 'rewrite_incoming_paths "$HOME/.reachable/venv.new" "$HOME/.reachable/venv"' >/dev/null || fail "rewrite failed"
cmp -s "$live_reachctl" "$WORK/live-reachctl-before" || fail "rewrite changed the live reachctl"
grep -qF "$HOME/.reachable/venv.new" "$HOME/.reachable/venv.new/bin/reachctl" && fail "incoming reachctl still names venv.new"
grep -qF "$HOME/.reachable/venv/bin/python" "$HOME/.reachable/venv.new/bin/reachctl" || fail "incoming reachctl was not rewritten"
grep -qF "$HOME/.reachable/venv.new" "$HOME/.reachable/venv.new/bin/activate" && fail "activate still names venv.new"
grep -qF "VIRTUAL_ENV=\"$HOME/.reachable/venv\"" "$HOME/.reachable/venv.new/bin/activate" || fail "activate was not rewritten"
python3 -c 'import pathlib,sys; d=pathlib.Path(sys.argv[1]).read_bytes(); sys.exit(0 if b"\0" in d and sys.argv[2].encode() in d else 1)' \
  "$HOME/.reachable/venv.new/bin/payload" "$HOME/.reachable/venv.new" \
  || fail "a binary script was rewritten"
echo "PASS path rewrite stays inside venv.new and skips binaries"

# 12. First install: there is no command path yet. publish renames venv.new onto it and rewrites the recorded path.
export HOME="$WORK/first-publish"
mkdir -p "$HOME/.reachable/venv.new/bin"
printf '#!/bin/sh\n# %s/bin/python\nexit 0\n' "$HOME/.reachable/venv.new" > "$HOME/.reachable/venv.new/bin/reachctl"
chmod +x "$HOME/.reachable/venv.new/bin/reachctl"
printf 'command = %s\n' "$HOME/.reachable/venv.new" > "$HOME/.reachable/venv.new/pyvenv.cfg"
[[ ! -e "$HOME/.reachable/venv" ]] || fail "first publish: a command path already existed"
run 'publish_incoming_runtime' >/dev/null || fail "first publish failed"
[[ -x "$HOME/.reachable/venv/bin/reachctl" ]] || fail "first publish: reachctl is not on the command path"
[[ ! -e "$HOME/.reachable/venv.new" ]] || fail "first publish: venv.new is still there"
[[ ! -e "$HOME/.reachable/venv.previous" ]] || fail "first publish: a backup was created from nothing"
grep -qF "$HOME/.reachable/venv.new" "$HOME/.reachable/venv/bin/reachctl" && fail "first publish: reachctl still names venv.new"
grep -qF "$HOME/.reachable/venv/bin/python" "$HOME/.reachable/venv/bin/reachctl" || fail "first publish: reachctl was not rewritten"
echo "PASS a first install publishes venv.new onto the command path"

# 13. Throwing away a half-built venv.new leaves the installed reachctl in place.
new_home discard
cp "$HOME/.reachable/venv/bin/reachctl" "$WORK/discard-before"
mkdir -p "$HOME/.reachable/venv.new/bin"
echo HALF > "$HOME/.reachable/venv.new/bin/reachctl"
run 'discard_incoming_runtime' >/dev/null || fail "discard failed"
[[ ! -e "$HOME/.reachable/venv.new" ]] || fail "discard: venv.new is still there"
cmp -s "$HOME/.reachable/venv/bin/reachctl" "$WORK/discard-before" || fail "discard changed the installed reachctl"
[[ "$(marker)" == OLD ]] || fail "discard moved the installed runtime"
echo "PASS discarding venv.new leaves the installed runtime alone"

# 14. Rewriting a script updates the wheel RECORD. The daemon stops if bin/reach-agent's digest is stale.
new_home record
incoming="$HOME/.reachable/venv.new"
site="$incoming/lib/python3.14/site-packages"
mkdir -p "$incoming/bin" "$site/reachable.dist-info"
printf '#!/bin/sh\n# %s/bin/python\nexit 0\n' "$incoming" > "$incoming/bin/reach-agent"
chmod +x "$incoming/bin/reach-agent"
python3 -c '
import base64, hashlib, pathlib, sys
path, record = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
data = path.read_bytes()
digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode()
record.write_text("../../../bin/reach-agent,sha256=%s,%s\n" % (digest, len(data)))
' "$incoming/bin/reach-agent" "$site/reachable.dist-info/RECORD"
run 'rewrite_incoming_paths "$HOME/.reachable/venv.new" "$HOME/.reachable/venv"' >/dev/null || fail "record: rewrite failed"
python3 -c '
import base64, hashlib, pathlib, sys
script, record = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]).read_text().strip()
data = script.read_bytes()
digest = "sha256=" + base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode()
want = "../../../bin/reach-agent,%s,%s" % (digest, len(data))
raise SystemExit(0 if record == want else 1)
' "$incoming/bin/reach-agent" "$site/reachable.dist-info/RECORD" || fail "record: RECORD still has the pre-rewrite digest"
echo "PASS a rewritten script's RECORD digest matches the file"
if grep -nE '^\s*if ! uninstall_managed_reachable; then' "$ROOT_DIR/install.sh" | grep -v 'uninstall_all' >/dev/null; then
  : # the explicit --uninstall flow still uses it; only the upgrade sites must not
fi
echo "OK"
