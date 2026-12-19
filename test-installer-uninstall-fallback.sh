#!/usr/bin/env bash
# T20 (B7-UNINSTALL-OPTION-C C3 path 4, case 8): `install.sh --uninstall` with no
# working runtime. Until B7 it exited 1 and removed nothing. Now it fetches
# uninstall_core.py + uninstall-layout.json from the release it resolved, checks
# both by SHA-384 against the signed release manifest (the same openssl bootstrap
# as the wheel), and runs `uninstall_core.py --full`. The removal itself (records,
# U3 order, delete guard, b285 leftovers) is reach-core's and tested there; this
# serves a recording uninstall_core.py and proves the installer's half.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }

# A release signed by a test root; the installer copy pins that root.
openssl ecparam -name secp384r1 -genkey -noout -out "$WORK/root.pem" 2>/dev/null
MLDSA="$(head -c 2592 /dev/urandom | base64 | tr -d '\n')"
DIST="$WORK/dist"; mkdir -p "$DIST"
echo "print('verifier')" > "$DIST/verify_release_manifest.py"
echo "cryptography==50.0.2 --hash=sha256:00" > "$DIST/constraints.txt"
cat > "$DIST/uninstall_core.py" <<'PY'
import json, os, pathlib, sys
here = pathlib.Path(__file__).resolve().parent
assert (here / "uninstall-layout.json").is_file(), "layout not beside the script"
with open(os.path.join(os.environ["HOME"], "core-args"), "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
sys.exit(int(os.environ.get("STUB_CORE_EXIT", "0")))
PY
echo '{"schema": 1}' > "$DIST/uninstall-layout.json"
echo '{"ok": true, "version": "9.9.9"}' > "$DIST/latest.json"
PINNED="$(python3 - "$DIST" "$WORK/root.pem" "$MLDSA" <<'PY'
import base64, hashlib, json, pathlib, subprocess, sys
d, root, mldsa = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
rel = d.parent / "release.pem"
subprocess.run(["openssl", "ecparam", "-name", "secp384r1", "-genkey", "-noout", "-out", str(rel)],
               check=True, capture_output=True)
def spki(pem):
    return base64.b64encode(subprocess.run(["openssl", "ec", "-in", pem, "-pubout", "-outform", "DER"],
                                           capture_output=True, check=True).stdout).decode()
def entry(pub, role):
    h = hashlib.sha384(base64.b64decode(pub)).hexdigest()
    return {"key_id": h[:32], "pubkey": pub, "role": role, "spki_sha384": h}
root_e, mldsa_e = entry(spki(root), "root-ecdsa-p384"), entry(mldsa, "root-mldsa-87")
fp = base64.b64encode(hashlib.sha384("\n".join(sorted([root_e["spki_sha384"], mldsa_e["spki_sha384"]])).encode()).digest()).decode()
(d / "key-list.json").write_text(json.dumps({
    "schema": "reachable.key-list.v1", "scope": "reachable-keylist", "version": 2,
    "issued_at": "2026-10-17T00:00:00Z", "root_fingerprint": fp,
    "keys": [root_e, mldsa_e, entry(spki(str(rel)), "release-ecdsa-p384")], "rekor_keys": [], "revoked": []}, sort_keys=True))
subprocess.run(["openssl", "dgst", "-sha384", "-sign", root, "-out", str(d / f"key-list.{root_e['key_id']}.sig"),
                str(d / "key-list.json")], check=True)
arts = [{"name": n, "sha384": hashlib.sha384((d / n).read_bytes()).hexdigest()}
        for n in ("verify_release_manifest.py", "constraints.txt", "uninstall_core.py", "uninstall-layout.json")]
(d / "reachable-signed-manifest.json").write_text(json.dumps({
    "schema": "reachable.release-manifest.v1", "scope": "reachable-release", "artifacts": arts}, sort_keys=True))
subprocess.run(["openssl", "dgst", "-sha384", "-sign", str(rel), "-out", str(d / "reachable-signed-manifest.json.p384.sig"),
                str(d / "reachable-signed-manifest.json")], check=True)
print(fp)
PY
)"
INSTALLER="$WORK/install.sh"
sed "s|^REACHABLE_ROOT_FINGERPRINT='.*'|REACHABLE_ROOT_FINGERPRINT='$PINNED'|" "$ROOT_DIR/install.sh" > "$INSTALLER"
grep -Fq "REACHABLE_ROOT_FINGERPRINT='$PINNED'" "$INSTALLER" || fail "could not pin the test root"

mkdir -p "$WORK/stubs" "$WORK/app"
printf '#!/usr/bin/env bash\necho "unexpected network request" >&2\nexit 91\n' > "$WORK/stubs/curl"
chmod +x "$WORK/stubs/curl"

new_home() { local h="$WORK/home-$1"; mkdir -p "$h"; echo "$h"; }
run() {  # run <home> <path> args...; output in $WORK/out
    local h="$1" p="$2"; shift 2
    (cd "$WORK/app" && HOME="$h" PATH="$p" REACHABLE_DIST_ROOT="$DIST" bash "$INSTALLER" --channel candidate --uninstall "$@") \
        > "$WORK/out" 2>&1
}
P="$WORK/stubs:$PATH"

# 1. Nothing of Reachable's: says so, exit 0, the uninstaller is not fetched.
h="$(new_home empty)"
run "$h" "$P" --yes --no-export || fail "empty HOME: exit $? $(cat "$WORK/out")"
grep -q "Nothing to uninstall." "$WORK/out" || fail "empty HOME: no 'Nothing to uninstall.'"
[[ ! -e "$h/core-args" ]] || fail "empty HOME ran the uninstaller"

# 2. ~/.reachable with no venv: the verified release files run with --full --yes and the export choice.
h="$(new_home noruntime)"; mkdir -p "$h/.reachable"
run "$h" "$P" --yes --no-export || fail "no runtime: exit $? $(cat "$WORK/out")"
[[ "$(cat "$h/core-args")" == "--full --yes --no-export" ]] || fail "no runtime: core args '$(cat "$h/core-args")'"
grep -q "No REACHABLE runtime" "$WORK/out" && fail "the old refusal is still printed"

# 3. Its exit code is the installer's (something left => 1).
rm -f "$h/core-args"
if (export STUB_CORE_EXIT=1; run "$h" "$P" --yes --no-export); then fail "a failed uninstall exited 0"; fi
[[ -s "$h/core-args" ]] || fail "exit-1 case did not run the uninstaller"

# 4. --yes with no export choice is refused before anything runs (Q1).
rm -f "$h/core-args"
if run "$h" "$P" --yes; then fail "--yes without an export choice was accepted"; fi
[[ ! -e "$h/core-args" ]] || fail "--yes without an export choice ran the uninstaller"

# 5. No terminal and no --yes: refused (Q1). Only provable where this test has no /dev/tty.
if ! { : < /dev/tty; } 2>/dev/null; then
    if run "$h" "$P" --no-export < /dev/null; then fail "no terminal and no --yes was accepted"; fi
    [[ ! -e "$h/core-args" ]] || fail "no terminal and no --yes ran the uninstaller"
    grep -q -- "--yes" "$WORK/out" || fail "the no-terminal refusal does not name --yes"
fi

# 6. A file that differs from the manifest is refused; nothing runs, nothing is removed.
cp "$DIST/uninstall_core.py" "$WORK/core.good"
echo "# tampered" >> "$DIST/uninstall_core.py"
if run "$h" "$P" --yes --no-export; then fail "a tampered uninstall_core.py was accepted"; fi
grep -q "The uninstaller files did not match the release. Nothing was removed." "$WORK/out" \
    || fail "tamper: wrong message: $(cat "$WORK/out")"
[[ ! -e "$h/core-args" && -d "$h/.reachable" ]] || fail "tamper: something ran or was removed"
cp "$WORK/core.good" "$DIST/uninstall_core.py"

# 7. No python3 on PATH: says so, exit 1, nothing removed.
NOPY="$WORK/nopy"; mkdir -p "$NOPY"
for d in /bin /usr/bin; do
    for t in "$d"/*; do
        n="${t##*/}"; case "$n" in python*) continue ;; esac
        [[ -e "$NOPY/$n" ]] || ln -s "$t" "$NOPY/$n"
    done
done
if run "$h" "$WORK/stubs:$NOPY" --yes --no-export; then fail "no python3: exit 0"; fi
grep -q "python3 isn't installed, so nothing could be removed" "$WORK/out" || fail "no python3: $(cat "$WORK/out")"
[[ -d "$h/.reachable" ]] || fail "no python3: something was removed"

echo "PASS: T20 no-runtime --uninstall fetches, verifies and runs the release's uninstaller"
