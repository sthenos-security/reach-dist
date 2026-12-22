#!/bin/bash
# =============================================================================
#
#  ██████╗ ███████╗ █████╗  ██████╗██╗  ██╗ █████╗ ██████╗ ██╗     ███████╗
#  ██╔══██╗██╔════╝██╔══██╗██╔════╝██║  ██║██╔══██╗██╔══██╗██║     ██╔════╝
#  ██████╔╝█████╗  ███████║██║     ███████║███████║██████╔╝██║     █████╗  
#  ██╔══██╗██╔══╝  ██╔══██║██║     ██╔══██║██╔══██║██╔══██╗██║     ██╔══╝  
#  ██║  ██║███████╗██║  ██║╚██████╗██║  ██║██║  ██║██████╔╝███████╗███████╗
#  ╚═╝  ╚═╝╚══════╝╚═╝  ╚═╝ ╚═════╝╚═╝  ╚═╝╚═╝  ╚═╝╚═════╝ ╚══════╝╚══════╝
#
#  Installer (GitHub CLI Edition)
#  Copyright © 2026 Sthenos Security, Inc. All rights reserved.
#
#  Usage:
#
#    # Standard install (no auth required).  Installs the scanner AND the
#    # continuous surface: daemon, agent hooks, MCP server, generated skills.
#    curl -fsSL https://sthenosec.com/download/install.sh | bash
#
#    # Scanner only — CI runners and other ephemeral, non-interactive hosts
#    curl -fsSL https://sthenosec.com/download/install.sh | bash -s -- --no-vibe
#
#    # Local wheel install
#    ./install.sh --wheel /path/to/reachable-<version>-<platform>.whl
#
#  Other options:
#    ./install.sh --update          # Upgrade with backup
#    ./install.sh --clean           # Clean install (removes data)
#    ./install.sh --version <ver>   # Install specific version
#    ./install.sh --channel candidate --dist-base-url <draft-assets-url>
#
# =============================================================================

set -euo pipefail

INSTALLER_START_PWD="${PWD:-$(pwd -P 2>/dev/null || pwd)}"
REACHABLE_TMP_ROOT="$HOME/.reachable/tmp"
REACHABLE_INSTALL_LOG_DIR="${REACHABLE_INSTALL_LOG_DIR:-$HOME/.reachable/logs/install}"
PUBLIC_INSTALL_URL="${PUBLIC_INSTALL_URL:-https://sthenosec.com/download/install.sh}"
LATEST_MANIFEST_URL="${LATEST_MANIFEST_URL:-https://sthenosec.com/download/latest.json}"
REACHABLE_DOWNLOAD_RETRIES="${REACHABLE_DOWNLOAD_RETRIES:-3}"
REACHABLE_DOWNLOAD_RETRY_DELAY="${REACHABLE_DOWNLOAD_RETRY_DELAY:-5}"
REACHABLE_DOWNLOAD_CONNECT_TIMEOUT="${REACHABLE_DOWNLOAD_CONNECT_TIMEOUT:-20}"
REACHABLE_DOWNLOAD_MAX_TIME="${REACHABLE_DOWNLOAD_MAX_TIME:-600}"
# Every network call and every runtime command this script runs is bounded.
# Metadata requests (latest.json, the GitHub releases API) are small JSON;
# REACHABLE_API_MAX_TIME bounds each one end to end.
REACHABLE_API_MAX_TIME="${REACHABLE_API_MAX_TIME:-60}"
# `reachctl doctor --full` installs scanners and downloads the vulnerability
# database; the message printed before it promises "timeout: 10 minutes".
REACHABLE_DOCTOR_MAX_TIME="${REACHABLE_DOCTOR_MAX_TIME:-600}"
REACHABLE_SELFTEST_MAX_TIME="${REACHABLE_SELFTEST_MAX_TIME:-300}"
# `reachctl vibe wire-workspace`; with --baseline it also runs the first
# scan, which on a large repository takes far longer than the wiring itself.
REACHABLE_WIRE_MAX_TIME="${REACHABLE_WIRE_MAX_TIME:-900}"
REACHABLE_WIRE_BASELINE_MAX_TIME="${REACHABLE_WIRE_BASELINE_MAX_TIME:-14400}"
REACHABLE_PIP_ATTEMPTS="${REACHABLE_PIP_ATTEMPTS:-3}"
REACHABLE_PIP_RETRIES="${REACHABLE_PIP_RETRIES:-5}"
REACHABLE_PIP_TIMEOUT="${REACHABLE_PIP_TIMEOUT:-120}"
REACHABLE_PIP_PROGRESS_BAR="${REACHABLE_PIP_PROGRESS_BAR:-off}"
REACHABLE_PIP_VERBOSE="${REACHABLE_PIP_VERBOSE:-0}"
# pip's download cache lives inside ~/.reachable, so uninstall removes it with
# everything else. It used to land in the user's shared ~/.cache/pip (~130 MB,
# INSTALLER-JOURNEY J4, 2026-11-18), which uninstall must not touch.
REACHABLE_PIP_CACHE_DIR="$HOME/.reachable/cache/pip"
REACHABLE_INSTALLER_AGENT_SETUP="${REACHABLE_INSTALLER_AGENT_SETUP:-0}"
if [[ "$REACHABLE_INSTALLER_AGENT_SETUP" == "1" ]]; then
    REACHABLE_INSTALL_PROGRESS_INTERVAL="${REACHABLE_INSTALL_PROGRESS_INTERVAL:-60}"
else
    REACHABLE_INSTALL_PROGRESS_INTERVAL="${REACHABLE_INSTALL_PROGRESS_INTERVAL:-30}"
fi
REACHABLE_DIST_ROOT="${REACHABLE_DIST_ROOT:-}"
REACHABLE_DIST_BASE_URL="${REACHABLE_DIST_BASE_URL:-}"
INSTALL_LOG=""
SKIP_RUNTIME_INSTALL=false

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------
REPO="sthenos-security/reach-dist"
RELEASES_API_TOKEN="${GITHUB_TOKEN:-${MCP_GITHUB_TOKEN:-}}"

# One way to call the GitHub API: bounded by REACHABLE_API_MAX_TIME, and the
# token (when there is one) passed on stdin via --config, never as an
# argument (F-006a, CWE-214: argv is readable by every user through `ps`).
github_curl() {
    local -a bounded=(--connect-timeout "$REACHABLE_DOWNLOAD_CONNECT_TIMEOUT" --max-time "$REACHABLE_API_MAX_TIME")
    if [[ -n "${RELEASES_API_TOKEN:-}" ]]; then
        printf 'header = "Authorization: Bearer %s"\n' "${RELEASES_API_TOKEN}" \
            | curl --config - "${bounded[@]}" "$@"
    else
        curl "${bounded[@]}" "$@"
    fi
}

# Whether a GitHub token is configured, as a word safe to put in argv. The
# JSON parsers below need to know only that, never the token itself.
api_token_state() {
    if [[ -n "${RELEASES_API_TOKEN:-}" ]]; then
        echo "with-token"
    else
        echo "no-token"
    fi
}

# One attempt. Prints "<http_code> <bytes> <seconds>"; exit status is curl's.
_download_once() {
    local url="$1" partial="$2"
    shift 2
    local -a args=(--fail --location --silent --show-error
        --write-out "%{http_code} %{size_download} %{time_total}"
        --connect-timeout "$REACHABLE_DOWNLOAD_CONNECT_TIMEOUT"
        --max-time "$REACHABLE_DOWNLOAD_MAX_TIME"
        "$@" -o "$partial" "$url")
    if [[ -n "${RELEASES_API_TOKEN:-}" ]]; then
        printf 'header = "Authorization: Bearer %s"\n' "${RELEASES_API_TOKEN}" | curl --config - "${args[@]}"
    else
        curl "${args[@]}"
    fi
}

# Bounded attempts (1 + REACHABLE_DOWNLOAD_RETRIES), the delay doubling from
# REACHABLE_DOWNLOAD_RETRY_DELAY. Only transient failures are retried: a
# timeout, a dropped or refused connection, HTTP 408, 429 or 5xx. Any other
# HTTP status (404, 403, ...) and every TLS or certificate failure fail at
# once: retrying a refusal or an integrity failure only hides it.
# test-installer-download-retries.sh proves recovery, exhaustion and fail-fast.
download_with_retries() {
    local label="$1"
    local url="$2"
    local output="$3"
    shift 3
    local partial="${output}.part.$$"
    local attempts=$((REACHABLE_DOWNLOAD_RETRIES + 1))
    local delay="$REACHABLE_DOWNLOAD_RETRY_DELAY"
    local attempt=1 rc stats code transient

    print_info "$label"
    print_info "Timeout: ${REACHABLE_DOWNLOAD_MAX_TIME}s; retries: ${REACHABLE_DOWNLOAD_RETRIES}"
    while true; do
        rm -f "$partial"
        rc=0
        stats=$(_download_once "$url" "$partial" "$@") || rc=$?
        code="${stats%% *}"
        if [[ $rc -eq 0 ]]; then
            mv "$partial" "$output"
            read -r _ bytes secs <<<"$stats"
            echo "  downloaded $bytes bytes in ${secs}s"
            return 0
        fi
        rm -f "$partial"
        transient=no
        case "$code" in
            408|429|5[0-9][0-9]) transient=yes ;;
            000|"")
                # No HTTP answer: 6 resolve, 7 connect, 18 partial, 28 timeout,
                # 52 empty reply, 55 send, 56 receive. Anything else (TLS 35,
                # certificate 60, ...) is not transient.
                case "$rc" in 6|7|18|28|52|55|56) transient=yes ;; esac ;;
        esac
        if [[ $transient == no ]]; then
            echo "  attempt $attempt: HTTP ${code:-none}, curl exit $rc; not retried"
            return 1
        fi
        if (( attempt >= attempts )); then
            echo "  attempt $attempt of $attempts: HTTP ${code:-none}, curl exit $rc; giving up"
            return 1
        fi
        echo "  attempt $attempt of $attempts: HTTP ${code:-none}, curl exit $rc; retrying in ${delay}s"
        sleep "$delay"
        attempt=$((attempt + 1))
        delay=$((delay * 2))
    done
}

# The supported CPython range, in ONE place. It must equal reach-core's pyproject
# classifiers and the release's wheel matrix (tests/test_installer_python_range.py).
# Local dev builds (reach-core scripts/build-local-plugin-install.sh) lift only the
# upper bound by rewriting the marked line; the shipped installer never does.
REACHABLE_PY_MIN_MINOR=11
REACHABLE_PY_MAX_MINOR=14   # local-dev-upper-bound
REACHABLE_PY_RANGE_SENTENCE="Supported: macOS and Linux. Windows is not supported. Requires Python 3.${REACHABLE_PY_MIN_MINOR} to 3.${REACHABLE_PY_MAX_MINOR}."

# Refuse, naming the range and the Python this machine does have (first of
# $PYTHON, python3, which is the default a user would expect to be used).
refuse_unsupported_python() {
    local c found="" path ver
    for c in "${PYTHON:-}" python3; do
        [[ -n "$c" ]] && path="$(command -v "$c" 2>/dev/null)" && [[ -x "$path" ]] || continue
        ver="$("$path" -c "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}')" 2>/dev/null || true)"
        if [[ -n "$ver" ]]; then found="Found: Python $ver at $path"; break; fi
    done
    echo "$REACHABLE_PY_RANGE_SENTENCE"
    echo "${found:-Found: no usable Python on PATH}"
    exit 1
}

resolve_python_bin() {
    local candidate
    local candidates=()
    if [[ -n "${PYTHON:-}" ]]; then
        candidates+=("$PYTHON")
    fi
    candidates+=(python3.14 python3.13 python3.12 python3.11 python3)

    for candidate in "${candidates[@]}"; do
        if ! command -v "$candidate" >/dev/null 2>&1; then
            continue
        fi
        local path
        path="$(command -v "$candidate")"
        if [[ ! -x "$path" ]]; then
            continue
        fi
        # Never run the installer on the managed venv's own python. The plugin's
        # setup.sh exports PYTHON=$HOME/.reachable/venv/bin/python, and an
        # install that rebuilds the venv `rm -rf`s it -- deleting the
        # interpreter mid-run, so the next `"$PY_BIN" -m venv` fails and leaves
        # no venv at all (reported on Linux 2026-10-26). Use the interpreter the
        # venv was created from; a venv python that cannot start is skipped like
        # any other unusable candidate.
        case "$path" in
            "$HOME/.reachable/venv/"*)
                if ! path="$("$path" -c 'import sys; print(sys._base_executable)' 2>/dev/null)"; then
                    continue
                fi
                ;;
        esac
        local version
        version="$("$path" -c "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}')" 2>/dev/null || true)"
        if [[ -z "$version" ]]; then
            continue
        fi
        local major minor
        major="$(echo "$version" | cut -d. -f1)"
        minor="$(echo "$version" | cut -d. -f2)"
        if [[ "$major" -eq 3 && "$minor" -ge "$REACHABLE_PY_MIN_MINOR" && "$minor" -le "$REACHABLE_PY_MAX_MINOR" ]]; then
            # Containers like python:3.11 may expose multiple python3.x
            # binaries, but only the one matching the image has ensurepip.
            # Actually create a test venv; --help passes even without ensurepip.
            local test_venv
            test_venv="$(mktemp -d "${TMPDIR:-/tmp}/reachable-python-probe.XXXXXX")"
            if ! "$path" -m venv "$test_venv" >/dev/null 2>&1; then
                rm -rf "$test_venv"
                continue
            fi
            rm -rf "$test_venv"
            printf '%s\n' "$path"
            return 0
        fi
    done
    return 1
}

_manifest_version_from_json() {
    python3 -c "
import sys, json
data = json.load(sys.stdin)
if not isinstance(data, dict) or not data.get('ok'):
    sys.exit(1)
version = str(data.get('version', '')).strip()
if not version:
    sys.exit(1)
print(version)
"
}

candidate_dist_source_enabled() {
    [[ -n "${REACHABLE_DIST_ROOT:-}" || -n "${REACHABLE_DIST_BASE_URL:-}" ]]
}

resolve_version_from_candidate_dist() {
    if bundle_mode_enabled; then
        resolve_version_from_bundle
        return $?
    fi
    if [[ -n "${REACHABLE_DIST_ROOT:-}" ]]; then
        local manifest="${REACHABLE_DIST_ROOT%/}/latest.json"
        if [[ -f "$manifest" ]]; then
            _manifest_version_from_json < "$manifest"
            return 0
        fi
        return 1
    fi

    if [[ -n "${REACHABLE_DIST_BASE_URL:-}" ]]; then
        local response
        response=$(curl -fsSL --connect-timeout "$REACHABLE_DOWNLOAD_CONNECT_TIMEOUT" --max-time "$REACHABLE_API_MAX_TIME" \
            "${REACHABLE_DIST_BASE_URL%/}/latest.json" 2>/dev/null || true)
        if [[ -z "$response" ]]; then
            return 1
        fi
        echo "$response" | _manifest_version_from_json
        return 0
    fi

    return 1
}

# The latest version comes from the first-party download manifest and nowhere
# else. Until 2026-10-27 an unavailable manifest fell back to the newest entry
# of the reach-dist GitHub releases API -- a second, unvetted version source
# (INSTALLER-ATTESTATION §13.2: the version must not come from a pointer the
# channel can rewrite). Whatever is chosen here is still verified against the
# signed release manifest before anything is installed; this function only
# refuses to pick the version from a second list.
resolve_version() {
    local body err
    body="$(mktemp "${TMPDIR:-/tmp}/reachable-latest.XXXXXX")"
    err="$(mktemp "${TMPDIR:-/tmp}/reachable-latest-err.XXXXXX")"
    if ! curl -fsSL --connect-timeout "$REACHABLE_DOWNLOAD_CONNECT_TIMEOUT" --max-time "$REACHABLE_API_MAX_TIME" \
            -o "$body" "$LATEST_MANIFEST_URL" 2>"$err"; then
        echo "Error: could not fetch the release manifest ${LATEST_MANIFEST_URL}: $(tr '\n' ' ' < "$err")" >&2
        echo "  No other version source is used. Retry when it is reachable, or pin one: --version <version>" >&2
        rm -f "$body" "$err"
        return 1
    fi
    if ! _manifest_version_from_json < "$body"; then
        echo "Error: the release manifest ${LATEST_MANIFEST_URL} names no version (expected {\"ok\": true, \"version\": ...})" >&2
        rm -f "$body" "$err"
        return 1
    fi
    rm -f "$body" "$err"
}

list_releases() {
    local api_url="https://api.github.com/repos/${REPO}/releases"
    local response

    if ! response=$(github_curl -sL "$api_url"); then
        echo "Error: GitHub API request failed or timed out after ${REACHABLE_API_MAX_TIME}s: $api_url" >&2
        exit 1
    fi

    # Check installed version
    local installed="(not installed)"
    if [[ -f "$HOME/.reachable/venv/bin/reachctl" ]]; then
        installed=$("$HOME/.reachable/venv/bin/reachctl" version 2>/dev/null | head -1 || echo "unknown")
    fi

    echo ""
    echo "  REACHABLE — Available Releases"
    echo "  ══════════════════════════════════════════"
    echo "  Installed: $installed"
    echo ""

    echo "$response" | python3 -c "
import sys, json
data = json.load(sys.stdin)
if isinstance(data, dict):
    print('  Error:', data.get('message', 'unknown'))
    sys.exit(1)
if not isinstance(data, list):
    print('  No releases found')
    sys.exit(0)
for i, rel in enumerate(data[:10]):
    tag = rel.get('tag_name', '?')
    name = rel.get('name', '')
    date = rel.get('published_at', '')[:10]
    pre = ' (pre-release)' if rel.get('prerelease') else ''
    latest = ' ← latest' if i == 0 else ''
    assets = [a['name'] for a in rel.get('assets', []) if a['name'].endswith('.whl')]
    platforms = []
    for a in assets:
        if 'macosx' in a: platforms.append('macOS')
        elif 'manylinux' in a: platforms.append('Linux')
        elif 'win' in a: platforms.append('Windows')
    plat_str = ', '.join(sorted(set(platforms))) if platforms else 'no wheels'
    print(f'  {tag:20} {date}  [{plat_str}]{pre}{latest}')
if len(data) > 10:
    print(f'  ... and {len(data) - 10} older releases')
"

    echo ""
    echo "  Install a specific version:"
    echo "    curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --version 1.0.0b35"
    echo ""
}

release_tag_for_version() {
    local version="${1#v}"
    printf 'v%s\n' "$version"
}

# -----------------------------------------------------------------------------
# Air-gap bundle mode (AIRGAP-INSTALLER D36): the bundle is a release in scope
# reachable-airgap-bundle, so it installs through THIS installer and THIS
# verification -- the bundle directory is the dist root, nothing is fetched,
# and pip never reaches an index.
# -----------------------------------------------------------------------------
REACHABLE_AIRGAP_BUNDLE_ROOT="${REACHABLE_AIRGAP_BUNDLE_ROOT:-}"
BUNDLE_MANIFEST_NAME="reachable-signed-manifest.json"
BUNDLE_SCOPE="reachable-airgap-bundle"

bundle_mode_enabled() {
    [[ -n "${REACHABLE_AIRGAP_BUNDLE_ROOT:-}" ]]
}

# Extract a bundle tarball refusing anything but regular files and
# directories, absolute names and parent traversal (AIRGAP-INSTALLER C22),
# BEFORE a single member lands on disk.
# The signature verifier's own closure (cryptography, cffi, pycparser), cut
# from the signed constraints as a hash-pinned REQUIREMENTS file. Works with
# every pip a supported CPython (3.11-3.14) ships: pip before 26 ignores the
# hashes in a constraints file, so `-c constraints.txt cryptography` fails in
# --require-hashes mode. Tested by test-installer-verifier-oldest-pip.sh.
write_verifier_requirements() {
    awk 'BEGIN { keep = 0 }
         /^[A-Za-z0-9_.-]+==/ {
             name = tolower($1); sub(/==.*/, "", name)
             keep = (name == "cryptography" || name == "cffi" || name == "pycparser")
         }
         keep' "$1"
}

extract_bundle_archive() {
    local archive="$1" dest="$2"
    python3 -I - "$archive" "$dest" <<'BUNDLE_PY'
import sys, tarfile
archive, dest = sys.argv[1], sys.argv[2]
with tarfile.open(archive, "r:*") as tar:
    members = tar.getmembers()
    bad = [m.name for m in members
           if not (m.isfile() or m.isdir()) or m.name.startswith("/") or ".." in m.name.split("/")]
    if bad:
        sys.exit(f"bundle archive refused: unsafe member(s) {bad[:3]}")
    tar.extractall(dest, members=members, filter="data")
BUNDLE_PY
}

# The bundle root is the directory holding the bundle manifest: the given
# directory, or its single child (a tarball packed with a top-level folder).
locate_bundle_root() {
    local dir="$1"
    if [[ -f "$dir/$BUNDLE_MANIFEST_NAME" ]]; then
        printf '%s\n' "$dir"
        return 0
    fi
    local children=("$dir"/*/)
    if [[ ${#children[@]} -eq 1 && -f "${children[0]%/}/$BUNDLE_MANIFEST_NAME" ]]; then
        printf '%s\n' "${children[0]%/}"
        return 0
    fi
    return 1
}

# Names only: the version picks file names before verification; the signed
# manifest then binds every byte of those files.
resolve_version_from_bundle() {
    python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1])).get("version"); print(v) if v else sys.exit(1)' \
        "${REACHABLE_AIRGAP_BUNDLE_ROOT%/}/$BUNDLE_MANIFEST_NAME"
}

dist_artifact_source() {
    local name="$1"
    if bundle_mode_enabled && [[ "$name" == *.whl ]]; then
        printf '%s/wheelhouse/%s\n' "${REACHABLE_AIRGAP_BUNDLE_ROOT%/}" "$name"
    elif [[ -n "${REACHABLE_DIST_ROOT:-}" ]]; then
        printf '%s/%s\n' "${REACHABLE_DIST_ROOT%/}" "$name"
    elif [[ -n "${REACHABLE_DIST_BASE_URL:-}" ]]; then
        printf '%s/%s\n' "${REACHABLE_DIST_BASE_URL%/}" "$name"
    else
        # RELEASE_TAG is set during normal argument resolution, but this function is
        # also reachable before that runs. Derive it from VERSION rather than dying
        # on an unbound variable -- and refuse outright if neither is known, since a
        # download URL with an empty tag in it is a 404 dressed up as progress.
        local tag="${RELEASE_TAG:-}"
        if [[ -z "$tag" && -n "${VERSION:-}" ]]; then
            tag="$(release_tag_for_version "$VERSION")"
        fi
        if [[ -z "$tag" ]]; then
            echo "Error: cannot build a download URL for '$name': neither RELEASE_TAG nor VERSION is set." >&2
            return 1
        fi
        printf 'https://github.com/%s/releases/download/%s/%s\n' "$REPO" "$tag" "$name"
    fi
}

download_dist_artifact() {
    local label="$1"
    local name="$2"
    local output="$3"
    local source
    source="$(dist_artifact_source "$name")"

    if [[ -n "${REACHABLE_DIST_ROOT:-}" ]]; then
        local partial="${output}.part.$$"
        print_info "$label"
        print_info "Source: $source"
        rm -f "$partial"
        if [[ ! -f "$source" ]]; then
            return 1
        fi
        cp "$source" "$partial" && mv "$partial" "$output" \
            || { rm -f "$partial"; return 1; }
        return 0
    fi

    download_with_retries "$label" "$source" "$output"
}

VERSION=""
WHEEL_VERSION=""
RELEASE_TAG=""

# -----------------------------------------------------------------------------
# Parse Arguments
# -----------------------------------------------------------------------------
UPDATE_MODE=false
CUSTOM_VERSION=""
# The channel is signed into reachable-signed-manifest.json and passed to the
# verifier below. A candidate build must never silently resolve a public
# runtime, and a public install must never accept a private candidate manifest.
INSTALL_CHANNEL="public"
# true when "which version" came from the unsigned latest.json pointer; the
# release's signed current-release statement is then required (§13.8).
VERSION_FROM_LATEST_POINTER=false
CLEAN_DATA=false
LOCAL_WHEEL=""
AIRGAP_BUNDLE_INPUT=""
AIRGAP_MIRROR_ROOT=""
INSTALL_ONLY=false

# REACHABLE has one install mode.  The continuous surface — daemon, agent
# hooks, MCP registration, and generated skills/rules — is installed by
# default, because the skills loop is the product.  CI runners and other
# ephemeral, non-interactive hosts opt out explicitly with --no-vibe.
#
# ENABLE_VIBE_CODING is resolved once, after argument parsing, so the outcome
# never depends on flag order.  The resolved surface and the reason for it are
# always printed; there is no silent branch.
#
# No CI auto-detection happens here.  That decision has exactly one authority:
# the sthenosec.com/download/install.sh bootstrap, which detects
# GITHUB_ACTIONS / GITLAB_CI / CI, prints what it found, and forwards an
# explicit --no-vibe or --vibe to this script.  A second detector here would
# let a direct-download user and a bootstrap user get different answers on the
# same machine with no way to tell which one decided.
ENABLE_VIBE_CODING=true
# Flag that asked for the full surface ("" if none was passed).
VIBE_REQUESTED_FLAG=""
# Flag that asked for the scanner only ("" if none was passed).
NO_VIBE_REQUESTED_FLAG=""
# Human-readable reason for the resolved surface, printed in the summary.
VIBE_SURFACE_REASON="default"
VIBE_WORKSPACE=""
UNINSTALL_MODE=false
UNINSTALL_EXPORT_PATH=""
UNINSTALL_NO_EXPORT=false
# Set by run_vibe_setup when the workspace could not be wired; main exits 1 on it.
# Until 2026-10-27 every such path printed a warning and the installer still
# exited 0, which the plugin bootstrap read as "installed and wired".
VIBE_SETUP_FAILED=""
ASSUME_YES=false
# --allow-root: run as uid 0 (a container that runs as root). Refused otherwise (TP-D3).
ALLOW_ROOT=false
VIBE_RUN_BASELINE=false
VIBE_AGENTS=()
VIBE_UI_URL=""

while [[ $# -gt 0 ]]; do
    case $1 in
        --update|-u)
            UPDATE_MODE=true
            shift
            ;;
        --version|-v)
            CUSTOM_VERSION="$2"
            shift 2
            ;;
        --dist-root)
            REACHABLE_DIST_ROOT="$2"
            shift 2
            ;;
        --dist-base-url)
            REACHABLE_DIST_BASE_URL="$2"
            shift 2
            ;;
        --channel)
            INSTALL_CHANNEL="$2"
            shift 2
            ;;
        --clean)
            CLEAN_DATA=true
            shift
            ;;
        --uninstall)
            UNINSTALL_MODE=true
            shift
            ;;
        --export)
            UNINSTALL_EXPORT_PATH="$2"
            shift 2
            ;;
        --no-export)
            UNINSTALL_NO_EXPORT=true
            shift
            ;;
        --yes|-y)
            ASSUME_YES=true
            shift
            ;;
        --allow-root)
            ALLOW_ROOT=true
            shift
            ;;
        --wheel|-w)
            LOCAL_WHEEL="$2"
            shift 2
            ;;
        --bundle)
            # An air-gap bundle (tarball or unpacked directory). Installs offline
            # through the same verification as a release (AIRGAP-INSTALLER D36).
            AIRGAP_BUNDLE_INPUT="$2"
            shift 2
            ;;
        --mirror-root)
            # With --bundle: the transferred mirror directory holding the licence
            # (license/current.jwt) and the signed intel snapshot.
            AIRGAP_MIRROR_ROOT="$2"
            shift 2
            ;;
        --install-only)
            # Bundle-only: install the verified, locked wheelhouse without
            # importing enclave data, running doctor, or wiring a workspace.
            INSTALL_ONLY=true
            shift
            ;;
        --vibe-coding|--vibe)
            # Redundant with the default, but published agent plugins send it
            # on every install and the bootstrap forwards it, so it must keep
            # working.  It now means "wire the surface even on a host a wrapper
            # would otherwise treat as CI".
            VIBE_REQUESTED_FLAG="${VIBE_REQUESTED_FLAG:-$1}"
            shift
            ;;
        --no-vibe|--no-vibe-coding)
            # Scanner only: no daemon, no hooks, no MCP server, no skills.
            # Distinct from --no-auto-vibe/--no-baseline/--skip-vibe-baseline
            # below, which keep the surface and only suppress the baseline scan.
            NO_VIBE_REQUESTED_FLAG="${NO_VIBE_REQUESTED_FLAG:-$1}"
            shift
            ;;
        --agent)
            VIBE_REQUESTED_FLAG="${VIBE_REQUESTED_FLAG:-$1}"
            VIBE_AGENTS+=("$2")
            shift 2
            ;;
        --repo|--workspace)
            VIBE_WORKSPACE="$2"
            shift 2
            ;;
        --baseline|--baseline-scan)
            VIBE_REQUESTED_FLAG="${VIBE_REQUESTED_FLAG:-$1}"
            VIBE_RUN_BASELINE=true
            shift
            ;;
        --no-auto-vibe|--skip-vibe-baseline|--no-baseline)
            # Baseline-scan opt-out only. These say nothing about the surface:
            # the plugin's generated setup.sh passes --no-baseline on every run
            # and must keep getting the full surface, while a CI runner may pass
            # --no-vibe --no-baseline together and must keep getting neither.
            VIBE_RUN_BASELINE=false
            shift
            ;;
        --help|-h)
            echo "REACHABLE Installer"
            echo ""
            echo "Usage:"
            echo "  ./install.sh [OPTIONS]"
            echo ""
            echo "REACHABLE has one install mode. Every install gets the scanner AND the"
            echo "continuous surface: the local daemon, agent hooks, the MCP server, and"
            echo "the generated skills/rules. The skills loop is the product, so the"
            echo "component that delivers it is not an add-on."
            echo ""
            echo "Options:"
            echo "  --update, -u       Upgrade existing installation (backs up data)"
            echo "  --clean            Remove ~/.reachable (keys, settings, scan history, install"
            echo "                     record) before install. Lists what goes and asks first;"
            echo "                     with no terminal it needs --yes."
            echo "  --uninstall        Remove REACHABLE from this machine: agent plugins, MCP"
            echo "                     server, daemon, and ~/.reachable including scan history"
            echo "                     and credentials. Asks first; --yes skips the question."
            echo "  --yes, -y          Answer yes to the --uninstall or --clean confirmation"
            echo "  --allow-root       Run as root (uid 0), installing for the root user. Refused"
            echo "                     without it: as root the installer would leave root-owned"
            echo "                     files in your ~/.reachable. For containers that run as root."
            echo "  --export PATH      With --uninstall: save scan history and settings first"
            echo "  --no-export        With --uninstall: remove without saving an export"
            echo "  --version, -v VER  Install specific version (e.g., 1.0.0b35)"
            echo "  --wheel, -w FILE   Install from local wheel file (skips download)"
            echo "  --dist-root DIR    Install from a local signed dist artifact directory"
            echo "  --bundle PATH      Install from a signed air-gap bundle directory or archive"
            echo "  --mirror-root DIR  With --bundle: import the licence and intel snapshot"
            echo "  --install-only     With --bundle: offline locked install only; no mirror,"
            echo "                     doctor, selftest, daemon, workspace wiring or scans."
            echo "  --dist-base-url URL"
            echo "                     Install from a signed dist artifact base URL"
            echo "  --channel public|candidate"
            echo "                     Select the signed delivery channel. candidate is CI-only and"
            echo "                     requires a release-assets token plus --dist-root or --dist-base-url."
            echo "  --no-vibe          Install the scanner ONLY: no daemon, no agent hooks,"
            echo "                     no MCP server, no generated skills. This exists for CI"
            echo "                     runners and other ephemeral, non-interactive hosts: a"
            echo "                     pipeline is single-shot, often containerised, and has"
            echo "                     no supervisor for a filesystem-watching daemon, so"
            echo "                     starting one there is waste at best and a hang risk at"
            echo "                     worst. On a developer machine it removes the product"
            echo "                     you installed REACHABLE for — do not reach for it there."
            echo "  --no-vibe-coding   Alias for --no-vibe"
            echo "  --vibe             Wire the continuous surface explicitly. This is already"
            echo "                     the default; pass it to force the surface on a host that"
            echo "                     a wrapper would otherwise treat as CI, and because every"
            echo "                     published agent plugin sends it."
            echo "  --vibe-coding      Alias for --vibe"
            echo "  --agent NAME       Restrict agent wiring to a specific agent (implies --vibe)"
            echo "  --repo DIR         Repo root to wire (defaults to the current repo)"
            echo "  --baseline         Run the initial baseline scan (implies --vibe)"
            echo "  --no-baseline      Skip the baseline scan; the surface is still installed."
            echo "                     This is NOT --no-vibe. Baseline scans are opt-in already,"
            echo "                     so this is a compatibility no-op on its own."
            echo "  --no-auto-vibe     Alias for --no-baseline"
            echo "  --skip-vibe-baseline"
            echo "                     Alias for --no-baseline"
            echo "  --list, -l         List available releases"
            echo "  --help, -h         Show this help"
            echo ""
            echo "  --no-vibe cannot be combined with --vibe, --vibe-coding, --agent, or"
            echo "  --baseline: those ask for the surface --no-vibe removes. The installer"
            echo "  exits 2 rather than picking a winner."
            echo ""
            echo "  This script does not inspect the environment to decide the surface."
            echo "  ${PUBLIC_INSTALL_URL} detects GITHUB_ACTIONS / GITLAB_CI / CI,"
            echo "  prints what it found, and forwards --no-vibe or --vibe here explicitly."
            echo ""
            echo "Examples:"
            echo "  curl -fsSL ${PUBLIC_INSTALL_URL} | bash                  # Fresh install, full surface"
            echo "  curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --no-vibe  # CI runner: scanner only"
            echo "  curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --list     # Show available versions"
            echo "  curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --update   # Upgrade with backup"
            echo "  curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --clean    # Clean install (asks first)"
            echo "  curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --version 1.0.0b35"
            echo "  curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --agent codex"
            echo "  curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --baseline"
            echo "  REACHABLE_DIST_ROOT=/tmp/reachable-candidate ./install.sh --clean"
            echo "  curl -fsSL ${PUBLIC_INSTALL_URL} | REACHABLE_DIST_BASE_URL=https://example.test/reachable-candidate bash -s -- --clean"
            echo ""
            echo "Local checkout only (run from the reach-dist repo root):"
            echo "  ./install.sh --wheel ./file.whl"
            echo "  ./install.sh --no-vibe"
            echo ""
            exit 0
            ;;
        --list|-l)
            list_releases
            exit 0
            ;;
        *)
            echo "Unknown option: $1"
            echo "Use --help for usage"
            exit 1
            ;;
    esac
done

if [[ "$INSTALL_ONLY" == true && ( -z "$AIRGAP_BUNDLE_INPUT" || -n "$AIRGAP_MIRROR_ROOT" ) ]]; then
    echo "Error: --install-only requires --bundle and cannot be combined with --mirror-root (use full bundle mode for enclave setup)" >&2
    exit 2
fi

case "$INSTALL_CHANNEL" in
    public|candidate)
        ;;
    *)
        echo "Error: --channel must be public or candidate, got: $INSTALL_CHANNEL" >&2
        exit 2
        ;;
esac

if [[ "$INSTALL_CHANNEL" == "candidate" ]]; then
    if [[ -z "${RELEASES_API_TOKEN:-}" ]]; then
        echo "Error: --channel candidate requires the CI-only release-assets token in GITHUB_TOKEN." >&2
        exit 2
    fi
    if [[ -z "${REACHABLE_DIST_ROOT:-}" && -z "${REACHABLE_DIST_BASE_URL:-}" ]]; then
        echo "Error: --channel candidate requires --dist-root or --dist-base-url for the draft release assets." >&2
        exit 2
    fi
elif [[ -n "${REACHABLE_DIST_ROOT:-}" || -n "${REACHABLE_DIST_BASE_URL:-}" ]]; then
    echo "Error: --dist-root and --dist-base-url are candidate-only; pass --channel candidate explicitly." >&2
    exit 2
fi

# Resolve the install surface once, after the whole argv has been read, so the
# result is independent of flag order. Contradictory flags abort; they are never
# resolved in favour of one of them.
if [[ -n "$NO_VIBE_REQUESTED_FLAG" && -n "$VIBE_REQUESTED_FLAG" ]]; then
    echo "Error: $NO_VIBE_REQUESTED_FLAG cannot be combined with $VIBE_REQUESTED_FLAG" >&2
    echo "  $VIBE_REQUESTED_FLAG asks for the continuous surface (daemon, agent hooks," >&2
    echo "  MCP server, generated skills). $NO_VIBE_REQUESTED_FLAG removes it." >&2
    echo "  Pass one or the other, not both." >&2
    echo "  (--no-baseline / --no-auto-vibe / --skip-vibe-baseline are a different" >&2
    echo "   thing: they only skip the baseline scan and combine freely with either.)" >&2
    exit 2
fi

if [[ -n "$NO_VIBE_REQUESTED_FLAG" ]]; then
    ENABLE_VIBE_CODING=false
    VIBE_SURFACE_REASON="$NO_VIBE_REQUESTED_FLAG"
elif [[ -n "$VIBE_REQUESTED_FLAG" ]]; then
    ENABLE_VIBE_CODING=true
    VIBE_SURFACE_REASON="$VIBE_REQUESTED_FLAG"
else
    ENABLE_VIBE_CODING=true
    VIBE_SURFACE_REASON="default"
fi

if [[ -n "${REACHABLE_DIST_ROOT:-}" && -n "${REACHABLE_DIST_BASE_URL:-}" ]]; then
    echo "Error: use either REACHABLE_DIST_ROOT/--dist-root or REACHABLE_DIST_BASE_URL/--dist-base-url, not both"
    exit 1
fi

if [[ -n "${LOCAL_WHEEL:-}" ]] && candidate_dist_source_enabled; then
    echo "Error: --wheel cannot be combined with candidate dist source options"
    exit 1
fi

if [[ -n "$AIRGAP_BUNDLE_INPUT" ]]; then
    if [[ -n "${LOCAL_WHEEL:-}" ]] || candidate_dist_source_enabled; then
        echo "Error: --bundle cannot be combined with --wheel, --dist-root or --dist-base-url"
        exit 1
    fi
    if [[ -f "$AIRGAP_BUNDLE_INPUT" ]]; then
        mkdir -p "${REACHABLE_TMP_ROOT:-${TMPDIR:-/tmp}}"
        _bundle_unpacked="$(mktemp -d "${REACHABLE_TMP_ROOT:-${TMPDIR:-/tmp}}/bundle.XXXXXX")"
        extract_bundle_archive "$AIRGAP_BUNDLE_INPUT" "$_bundle_unpacked" || exit 1
        AIRGAP_BUNDLE_INPUT="$_bundle_unpacked"
    fi
    if [[ ! -d "$AIRGAP_BUNDLE_INPUT" ]]; then
        echo "Error: --bundle $AIRGAP_BUNDLE_INPUT is neither a bundle archive nor a directory"
        exit 1
    fi
    if ! REACHABLE_AIRGAP_BUNDLE_ROOT="$(locate_bundle_root "$(cd "$AIRGAP_BUNDLE_INPUT" && pwd)")"; then
        echo "Error: no $BUNDLE_MANIFEST_NAME in $AIRGAP_BUNDLE_INPUT: not a release-chain air-gap bundle (AIRGAP-INSTALLER D36)"
        exit 1
    fi
    REACHABLE_DIST_ROOT="$REACHABLE_AIRGAP_BUNDLE_ROOT"
    if [[ "$INSTALL_ONLY" != true && ( -z "$AIRGAP_MIRROR_ROOT" || ! -d "$AIRGAP_MIRROR_ROOT" ) ]]; then
        echo "Error: --bundle needs --mirror-root <dir>: the transferred mirror directory with the licence and the intel snapshot"
        exit 1
    fi
    # Later side installs (doctor: semgrep, guarddog) re-verify THIS bundle
    # through the product and install from its wheelhouse.
    export REACHABLE_AIRGAP_BUNDLE="$REACHABLE_AIRGAP_BUNDLE_ROOT"
fi

selector_looks_like_version() {
    local selector="${1:-}"
    [[ "$selector" =~ ^v?[0-9]+(\.[0-9]+){2}([A-Za-z0-9._-]+)?$ ]]
}

resolve_version_from_release_tag() {
    local tag="$1"
    local encoded_tag
    local api_url
    local response

    encoded_tag="$(python3 - "$tag" <<'PY'
import sys
from urllib.parse import quote

print(quote(sys.argv[1], safe=""))
PY
)"
    api_url="https://api.github.com/repos/${REPO}/releases/tags/${encoded_tag}"

    if ! response=$(github_curl -sL "$api_url"); then
        echo "Error: GitHub API request failed or timed out after ${REACHABLE_API_MAX_TIME}s: $api_url" >&2
        return 1
    fi

    echo "$response" | python3 -c "
import json
import re
import sys

data = json.load(sys.stdin)
if not isinstance(data, dict):
    sys.stderr.write('Error resolving release version: unexpected GitHub API response\\n')
    sys.exit(1)
if data.get('message') and not data.get('tag_name'):
    msg = str(data.get('message', 'unknown error'))
    has_token = sys.argv[2] == 'with-token'
    if 'rate limit' in msg.lower():
        if has_token:
            sys.stderr.write('Error: GitHub API rate limit exceeded even with GITHUB_TOKEN or MCP_GITHUB_TOKEN.\\n')
            sys.stderr.write('  Your token may be invalid or scoped incorrectly.\\n')
        else:
            sys.stderr.write('Error: GitHub API rate limit exceeded (unauthenticated).\\n')
            sys.stderr.write('  Fix option 1 - set a token and retry.\\n')
            sys.stderr.write('  Fix option 2 - wait about 1 hour for the rate limit to reset, then retry.\\n')
    else:
        sys.stderr.write('Error resolving release version for tag ' + sys.argv[1] + ': ' + msg + '\\n')
    sys.exit(1)

assets = data.get('assets') or []
for asset in assets:
    name = str(asset.get('name', '')).strip()
    match = re.match(r'^reachable-([^-]+)-.+\\.whl$', name)
    if match:
        print(match.group(1))
        sys.exit(0)

version = str(data.get('name', '')).strip()
if version and re.match(r'^v?[0-9]+(\\.[0-9]+){2}([A-Za-z0-9._-]+)?$', version):
    print(version.lstrip('v'))
    sys.exit(0)

sys.stderr.write('Error resolving release version for tag ' + sys.argv[1] + ': no reachable wheel assets found\\n')
sys.exit(1)
" "$tag" "$(api_token_state)"
}

apply_version_selection() {
    # --wheel mode doesn't need a version (extracted from wheel filename)
    if [[ -n "$LOCAL_WHEEL" ]]; then
        VERSION="local"
        WHEEL_VERSION="local"
        RELEASE_TAG="local"
    elif [[ -n "$CUSTOM_VERSION" ]]; then
        if selector_looks_like_version "$CUSTOM_VERSION"; then
            VERSION="${CUSTOM_VERSION#v}"
            WHEEL_VERSION="$VERSION"
            RELEASE_TAG="$(release_tag_for_version "$VERSION")"
        else
            RELEASE_TAG="$CUSTOM_VERSION"
            if candidate_dist_source_enabled; then
                VERSION=$(resolve_version_from_candidate_dist || true)
            else
                VERSION=$(resolve_version_from_release_tag "$RELEASE_TAG" || true)
            fi
            if [[ -z "$VERSION" ]]; then
                echo "Error: could not resolve wheel version for release tag $RELEASE_TAG"
                exit 1
            fi
            WHEEL_VERSION="$VERSION"
        fi
    else
        if candidate_dist_source_enabled; then
            VERSION=$(resolve_version_from_candidate_dist || true)
            if [[ -z "$VERSION" ]]; then
                echo "Error: candidate dist source requires --version or latest.json in the candidate artifact directory"
                exit 1
            fi
        else
            # resolve_version has already said why, on stderr.
            if ! VERSION=$(resolve_version); then
                exit 1
            fi
            VERSION_FROM_LATEST_POINTER=true
        fi
        if [[ -z "$VERSION" ]]; then
            echo "Error: could not resolve the latest version from ${LATEST_MANIFEST_URL}"
            exit 1
        fi
        WHEEL_VERSION="$VERSION"
        RELEASE_TAG="$(release_tag_for_version "$VERSION")"
    fi
}

# An unsupported OS is refused FIRST, by name. The Python check below runs
# before detect_environment, so without this a Windows host was told
# "Python 3.11+ not found" for a platform we never support (reach-core
# install-refusals, windows case, failing since 6731a52 on b264 and b265).
case "$(uname -s | tr '[:upper:]' '[:lower:]')" in
    darwin|linux) ;;
    *) echo "Error: Unsupported OS: $(uname -s)"; exit 1 ;;
esac

# Version resolution parses JSON with python3, before detect_environment
# checks for Python. On a host with no usable Python that printed
# "python3: command not found" twice and exited 127, never naming the
# requirement (reach-core docker/install-refusals.sh, no-python case).
if [[ -z "$LOCAL_WHEEL" && "$UNINSTALL_MODE" != true ]] && ! resolve_python_bin >/dev/null 2>&1; then
    refuse_unsupported_python
fi
if [[ "$UNINSTALL_MODE" != true ]]; then
    apply_version_selection
fi

# -----------------------------------------------------------------------------
# Colors & Formatting
# -----------------------------------------------------------------------------
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    BLUE='\033[0;34m'
    CYAN='\033[0;36m'
    BOLD='\033[1m'
    DIM='\033[2m'
    NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' CYAN='' BOLD='' DIM='' NC=''
fi

# -----------------------------------------------------------------------------
# Helper Functions
# -----------------------------------------------------------------------------

# Retag vendor wheels from native linux_* platform tags to manylinux_2_17_*
# so pip's --find-links resolver recognises them.  CI builds produce wheels
# with bare linux_aarch64 / linux_x86_64 tags because they're built on the
# target platform without auditwheel.  pip's resolver only matches manylinux_*
# tags when selecting wheels from a --find-links directory.
_retag_vendor_wheels() {
    local vendor_dir="$1"
    for whl in "$vendor_dir"/*.whl; do
        local base
        base=$(basename "$whl")
        local new="$base"
        new="${new//linux_aarch64/manylinux_2_17_aarch64.manylinux2014_aarch64}"
        new="${new//linux_x86_64/manylinux_2_17_x86_64.manylinux2014_x86_64}"
        if [ "$base" != "$new" ]; then
            mv "$vendor_dir/$base" "$vendor_dir/$new"
        fi
    done
}

# The distinct package names a vendor directory provides.
#
# Needed because the vendor dir is NOT always one wheel per package. macOS is
# the case that forced this: our own wheel is universal2, but psutil and
# ruamel.yaml.clib publish no universal2 wheel for cp314 -- only separate
# arm64 and x86_64 ones -- so the archive has to carry both and let pip choose.
# Installing the directory by glob instead makes pip try EVERY file, and the
# one for the other architecture is fatal:
#
#   ERROR: psutil-7.2.2-cp36-abi3-macosx_11_0_arm64.whl is not a supported
#          wheel on this platform
#
# Measured 2026-10-19 on an Intel macOS runner against b231. Naming the
# packages instead lets pip pick the wheel that fits, and still fails loudly
# when NONE fits -- which a "skip what doesn't match" loop would not.
_vendor_package_names() {
    local vendor_dir="$1" whl pkg
    for whl in "$vendor_dir"/*.whl; do
        [ -f "$whl" ] || continue
        pkg=$(basename "$whl" | sed 's/-[0-9].*//' | tr '[:upper:]' '[:lower:]' | tr '_' '-')
        echo "$pkg"
    done | sort -u
}

# Prove the vendor wheels we just installed can actually be imported.
#
# _retag_vendor_wheels above renames a CI-built `linux_<arch>` wheel to
# manylinux_2_17 so pip's resolver accepts it. That rename is a CLAIM about the
# binary's glibc floor, and nothing had ever checked it. CI built yara-python on
# ubuntu-24.04 (glibc 2.39), the rename said 2.17, pip believed the name, and
# the install finished green on python:3.14-slim-bookworm (glibc 2.36) with a
# yara.so that could not load:
#
#   ImportError: /lib/aarch64-linux-gnu/libc.so.6: version `GLIBC_2.38' not found
#
# guarddog imports yara unconditionally, so preflight then recorded guarddog as
# a failure and every `reachctl scan` refused to start -- with nothing on screen
# connecting that to an install that had reported success. Measured 2026-10-19
# on the published b230 aarch64 archive.
#
# An import is the only question that cannot be answered by a filename.

# The ONE vendor-package -> import-name map. `_verify_vendor_wheels_import`
# and `_managed_venv_proves_itself` both read it. They used to carry a map
# each; the second one guessed `${pkg//-/_}` for anything it did not list, so
# `ruamel-yaml-clib` became `import ruamel_yaml_clib` (not a module -- the
# wheel's top_level.txt is `_ruamel_yaml`), every healthy Linux venv failed the
# --update probe, and the installer deleted it. Shipped b231..b243, 2026-10-19
# to 2026-10-26. A package nobody registered is a loud failure, never a guess.
#
# Takes the package name as the stamp and the wheel spell it: lower-case,
# dashes (`basename | sed 's/-[0-9].*//' | tr A-Z a-z | tr _ -`).
_vendor_import_name() {
    case "$1" in
        yara-python)       echo "yara" ;;
        psutil)            echo "psutil" ;;
        ruamel-yaml-clib)  echo "_ruamel_yaml" ;;
        *)
            print_error "no import name registered for vendor package '$1'"
            print_error "Add it to _vendor_import_name in install.sh. Never guess one here:"
            print_error "a guessed name deleted every Linux venv on --update for a week."
            return 2
            ;;
    esac
}

# Vendor wheels whose import reaches OUTSIDE their own wheel. They cannot be
# probed standalone: vendor wheels go in before the dependency tree, so a
# missing sibling reads as a glibc failure. ruamel.yaml.clib is the case:
# its payload is the top-level _ruamel_yaml.so, whose Cython init runs
# `init ruamel.yaml.clib._ruamel_yaml` and therefore needs the pure-python
# ruamel.yaml parent that arrives two steps later. It is also not the risk
# the standalone probe exists for -- it comes from PyPI already carrying a
# real manylinux tag, while yara-python is the one built in CI whose tag we
# assign ourselves. `_managed_venv_proves_itself` runs after the whole tree
# is installed and DOES probe it.
_vendor_import_needs_dependency_tree() {
    case "$1" in
        ruamel-yaml-clib) return 0 ;;
        *)                return 1 ;;
    esac
}

_verify_vendor_wheels_import() {
    local vendor_dir="$1"
    local py="${REACHABLE_BUILD_VENV:-$HOME/.reachable/venv}/bin/python"
    local whl base pkg mod err
    for whl in "$vendor_dir"/*.whl; do
        [ -f "$whl" ] || continue
        base=$(basename "$whl")
        pkg=$(echo "$base" | sed 's/-[0-9].*//' | tr '[:upper:]' '[:lower:]' | tr '_' '-')
        if _vendor_import_needs_dependency_tree "$pkg"; then
            continue
        fi
        mod=$(_vendor_import_name "$pkg") || exit 1
        if ! err=$("$py" -c "import $mod" 2>&1); then
            print_error "Vendor wheel $base installed but cannot be imported:"
            print_error "  $(echo "$err" | tail -1)"
            print_error "This platform is below the wheel's real glibc floor."
            print_error "Report to: info@sthenosec.com"
            exit 1
        fi
    done
}

# Does the managed venv actually work, or does it only have the right version
# number? Called on the --update fast path, where nothing has been downloaded
# yet, so this probes what is ALREADY on disk rather than a vendor directory.
#
# Returns non-zero (i.e. "reinstall it") when:
#   * the .vendor-stamp is missing but the platform should have one -- an
#     install that lost its stamp also lost doctor's record of what is present;
#   * any package the stamp names cannot be imported by the venv python.
#
# Deliberately NOT a hardcoded module list: the stamp is the installer's own
# record of what it placed, so this cannot drift from what shipped.
_managed_venv_proves_itself() {
    local py="$HOME/.reachable/venv/bin/python"
    local stamp="$HOME/.reachable/venv/.vendor-stamp"
    local pkg mod

    [[ -x "$py" ]] || return 1

    if [[ ! -f "$stamp" ]]; then
        # No stamp. Either this install never had vendor wheels, or it lost the
        # record. Both are worth repairing on an explicit --update, and the
        # repair is the ordinary install path.
        print_info "no vendor stamp found under the managed venv"
        return 1
    fi

    while read -r pkg; do
        [[ -n "$pkg" ]] || continue
        # A stamped package with no registered import name aborts the
        # installer. It must NOT `return 1`: that return means "delete and
        # rebuild the venv", and this probe's one job is to never do that to
        # a venv it cannot actually judge.
        mod=$(_vendor_import_name "$pkg") || exit 1
        if ! env -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH \
             "$py" -c "import $mod" >/dev/null 2>&1; then
            print_info "vendor package '$pkg' is stamped but '$mod' does not import"
            return 1
        fi
    done < "$stamp"

    return 0
}

# Emit --only-binary flags for every package found in the vendor directory.
# This tells pip "never build these from source" — if the vendor wheel isn't
# compatible, pip fails fast instead of trying to compile C code without gcc.
# Outputs nothing if the vendor dir is empty or missing.
_vendor_only_binary_flags() {
    local vendor_dir="$1"
    if [ ! -d "$vendor_dir" ]; then
        return
    fi
    local whl_count
    whl_count=$(find "$vendor_dir" -maxdepth 1 -name "*.whl" 2>/dev/null | wc -l)
    if [ "$whl_count" -eq 0 ]; then
        return
    fi
    local flags=""
    for whl in "$vendor_dir"/*.whl; do
        # Extract package name from wheel filename (name-version-...)
        local pkg
        pkg=$(basename "$whl" | sed 's/-[0-9].*//' | tr '_' '-')
        # Deduplicate: only add if not already in flags
        case "$flags" in
            *"$pkg"*) ;;
            *) flags="$flags --only-binary $pkg" ;;
        esac
    done
    echo "$flags"
}

print_header() {
    echo ""
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "${BLUE}  $1${NC}"
    echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    log_event "HEADER $1"
}

print_step() {
    echo -e "\n${CYAN}▶${NC} ${BOLD}$1${NC}"
    log_event "STEP $1"
}

print_ok() {
    echo -e "  ${GREEN}✓${NC} $1"
    log_event "OK $1"
}

print_warn() {
    echo -e "  ${YELLOW}⚠${NC} $1"
    log_event "WARN $1"
}

print_error() {
    echo -e "  ${RED}✗${NC} $1"
    log_event "ERROR $1"
}

print_info() {
    echo -e "  ${DIM}$1${NC}"
}

timestamp_utc() {
    date -u +"%Y-%m-%dT%H:%M:%SZ"
}

epoch_seconds() {
    date +%s
}

log_event() {
    if [[ -n "${INSTALL_LOG:-}" ]]; then
        printf '[%s] %s\n' "$(timestamp_utc)" "$*" >> "$INSTALL_LOG"
    fi
}

setup_install_log() {
    mkdir -p "$REACHABLE_INSTALL_LOG_DIR"
    if [[ -z "${INSTALL_LOG:-}" ]]; then
        local stamp
        stamp="$(date -u +%Y%m%dT%H%M%SZ)"
        INSTALL_LOG="$REACHABLE_INSTALL_LOG_DIR/install-${stamp}-$$.log"
    fi
    touch "$INSTALL_LOG"
    chmod 600 "$INSTALL_LOG" 2>/dev/null || true
    exec > >(tee -a "$INSTALL_LOG") 2>&1
    print_info "Install log: $INSTALL_LOG"
}

configure_venv_pip_config() {
    local venv_dir="${1:-$HOME/.reachable/venv}"
    mkdir -p "$venv_dir"
    cat > "$venv_dir/pip.conf" <<EOF
[global]
timeout = ${REACHABLE_PIP_TIMEOUT}
retries = ${REACHABLE_PIP_RETRIES}
disable-pip-version-check = true
progress-bar = ${REACHABLE_PIP_PROGRESS_BAR}
EOF
    if bundle_mode_enabled; then
        # Every pip call in this venv is offline by construction: the bundle's
        # wheelhouse is the only index, now and for later side installs.
        printf 'no-index = true\nfind-links = %s/wheelhouse\n' "${REACHABLE_AIRGAP_BUNDLE_ROOT%/}" >> "$venv_dir/pip.conf"
    fi
    print_info "Pip config: $venv_dir/pip.conf"
}

managed_reachable_version() {
    local venv_python="$HOME/.reachable/venv/bin/python"
    if [[ ! -x "$venv_python" ]]; then
        return 1
    fi
    "$venv_python" - <<'PY' 2>/dev/null
from importlib import metadata
try:
    print(metadata.version("reachable"))
except metadata.PackageNotFoundError:
    raise SystemExit(1)
PY
}

uninstall_managed_reachable() {
    local venv_python="$HOME/.reachable/venv/bin/python"
    if [[ ! -x "$venv_python" ]]; then
        return 0
    fi
    "$venv_python" -u -m pip uninstall reachable -y
}

# An upgrade never takes the command path away while the new runtime is being built. Commands keep using
# ~/.reachable/venv. pip fills ~/.reachable/venv.new. Only after that tree's reachctl runs are its recorded paths
# rewritten to ~/.reachable/venv (a venv script remembers the directory it was created in), the old tree moved to
# venv.previous, and venv.new renamed to venv. A failure before that rename leaves the installed runtime where it
# is. A failure after it puts venv.previous back. Success deletes venv.previous only once the renamed reachctl runs.
# `pip uninstall` first, then a new venv, left nothing to run when pip or the network failed in between.
RUNTIME_RETIRED=0
# Set once record_install_manifest has written the row (REACHABLE-PLUGIN-NEXT-DESIGN §A8.8 L7).
MANIFEST_RECORDED=0
REACHABLE_BUILD_VENV="${REACHABLE_BUILD_VENV:-$HOME/.reachable/venv}"

runtime_has_reachctl() {
    [[ -x "$1/bin/reachctl" ]] || return 1
    "$1/bin/reachctl" version >/dev/null 2>&1
}

runtime_is_complete() {
    "$1/bin/python" -c "import reachable" >/dev/null 2>&1 && runtime_has_reachctl "$1"
}

# pyvenv.cfg and the scripts in bin/ record the directory python -m venv was given. Rewrite that prefix to the
# command path before the tree is renamed, so reachctl's first line is ~/.reachable/venv/bin/python.
rewrite_one_incoming_path() {
    local from="$1" to="$2" file="$3"
    [[ -f "$file" && ! -L "$file" ]] || return 0
    "${PY_BIN:-python3}" -c '
import pathlib, sys
src, dst, path = sys.argv[1:]
file = pathlib.Path(path)
data = file.read_bytes()
needle = src.encode()
if b"\0" in data or needle not in data:
    raise SystemExit(0)
file.write_bytes(data.replace(needle, dst.encode()))
' "$from" "$to" "$file"
}

rewrite_incoming_paths() {
    local from="$1" to="$2" file
    rewrite_one_incoming_path "$from" "$to" "$from/pyvenv.cfg"
    [[ -d "$from/bin" ]] || return 0
    for file in "$from/bin"/*; do
        rewrite_one_incoming_path "$from" "$to" "$file"
    done
}

discard_incoming_runtime() {
    rm -rf "$HOME/.reachable/venv.new"
}

# L7: after venv.previous is moved back over a tree that already has a row, record the restored tree. An older
# runtime without reach_agent.install_manifest is skipped: the daemon of such a build falls back to RECORD.
rerecord_restored_runtime() {
    local root="$HOME/.reachable/venv"
    if ! "$root/bin/python" -I -c 'import reach_agent.install_manifest' >/dev/null 2>&1; then
        print_info "The restored runtime has no install manifest module; no row is recorded for it."
        return 0
    fi
    # Not exit-on-failure: this runs inside the EXIT trap and must keep the installer's own exit code.
    ( record_install_manifest "$root" ) || print_error "Could not record the install manifest for the restored runtime."
}

restore_previous_runtime_on_failure() {
    local rc=$?
    if [[ "$RUNTIME_RETIRED" == 1 && "$rc" -ne 0 ]]; then
        # A hook may have started a daemon on the half-built venv since the install stopped it; it must not
        # run under the venv that is about to be replaced. If it cannot be stopped the function says so and the
        # old runtime still goes back: no runtime at all is worse.
        stop_managed_daemon || print_error "Could not stop a daemon running on the half-built runtime."
        rm -rf "$HOME/.reachable/venv"
        mv "$HOME/.reachable/venv.previous" "$HOME/.reachable/venv"
        RUNTIME_RETIRED=0
        print_warn "The upgrade did not finish: the previous runtime is back in place."
        # L7: a row written for the new tree must not stay the latest row under the restored one.
        if [[ "$MANIFEST_RECORDED" == 1 ]]; then
            MANIFEST_RECORDED=0
            rerecord_restored_runtime
        fi
    fi
    return "$rc"
}

# A kill (power loss, Ctrl-C twice, the OOM killer) cannot run the failure trap and leaves venv.previous beside a
# half-built venv. Called before an install and before an uninstall, it puts the previous runtime back.
recover_interrupted_upgrade() {
    local venv="$HOME/.reachable/venv" previous="$HOME/.reachable/venv.previous"
    [[ -d "$previous" ]] || return 0
    if runtime_is_complete "$venv"; then
        rm -rf "$previous"      # left by an upgrade that finished; the runtime in place is the working one
    else
        print_warn "An earlier upgrade was interrupted: putting its previous runtime back before going on."
        stop_managed_daemon
        rm -rf "$venv"
        mv "$previous" "$venv"
    fi
}

retire_previous_runtime() {
    local venv="$HOME/.reachable/venv" previous="$HOME/.reachable/venv.previous"
    recover_interrupted_upgrade
    [[ -d "$venv" ]] || return 0
    mv "$venv" "$previous"
    RUNTIME_RETIRED=1
    trap restore_previous_runtime_on_failure EXIT
}

commit_runtime() {
    if [[ "$RUNTIME_RETIRED" == 1 ]]; then
        RUNTIME_RETIRED=0
        trap - EXIT
        rm -rf "$HOME/.reachable/venv.previous"
    fi
}

# The new tree is already installed at venv.new and its reachctl has run. Rewrite its paths, stop the daemon, move
# the old tree aside, and rename venv.new onto the command path. Refuse to do any of that when the new reachctl is
# missing. After the rename, the command path's reachctl must run or the old tree comes back.
publish_incoming_runtime() {
    local incoming="$HOME/.reachable/venv.new"
    local live="$HOME/.reachable/venv"
    if ! runtime_has_reachctl "$incoming"; then
        print_error "The new runtime has no working reachctl at $incoming/bin/reachctl. The installed runtime was left in place."
        discard_incoming_runtime
        exit 1
    fi
    rewrite_incoming_paths "$incoming" "$live"
    stop_managed_daemon
    retire_previous_runtime
    if ! mv "$incoming" "$live"; then
        print_error "Could not move the new runtime into $live."
        exit 1
    fi
    if ! runtime_has_reachctl "$live"; then
        print_error "The new reachctl does not run at $live/bin/reachctl. Putting the previous runtime back."
        exit 1
    fi
    # The manifest is not recorded here. Doctor still installs scanners into this tree, and a row
    # sealed before that last write makes the new daemon reject its own install.
    REACHABLE_BUILD_VENV="$live"
}

# After the path rewrite and the rename. The new daemon reads this row only (state.db), not the previous install
# and not the wheel RECORD. A python that cannot import the module fails the install. A stand-in python that exits
# 0 without importing is the installer's own unit tests, which have no runtime to record.
record_install_manifest() {
    local root="$1"
    [[ -x "$root/bin/python" ]] || return 0
    # L4: byte-compile every .py so every .pyc is in the row. A .py that does not compile (a package's py2 or
    # template file that is never imported) has no .pyc and is listed as is; that alone must not fail the
    # install. compileall exits 1 for any such file, so decide by its output: every failure line must be a
    # per-file "Error compiling". Anything else (compileall could not run, a crash) fails the install.
    local compile_out compile_rc=0 line
    compile_out="$("$root/bin/python" -I -m compileall -q -j 0 "$root" 2>&1)" || compile_rc=$?
    if [[ "$compile_rc" -ne 0 ]]; then
        if ! grep -q '^\*\*\* Error compiling' <<<"$compile_out"; then
            print_error "Byte-compiling the runtime failed (exit $compile_rc), not on a source file."
            exit 1
        fi
        while IFS= read -r line; do
            case "$line" in
                '*** Error compiling '*) print_warn "Not compiled (no .pyc, listed as is): ${line#\*\*\* Error compiling }" ;;
            esac
        done <<<"$compile_out"
        if grep -qE '^(Traceback|[A-Za-z]*Error: .*(No module|cannot|Permission))' <<<"$compile_out"; then
            print_error "Byte-compiling the runtime hit an error that is not a source file error."
            exit 1
        fi
    fi
    # -I: record the installed distribution, not a source tree that happens to be on sys.path.
    # The MCP launcher is not in the wheel. It is written into this tree before the row, so the contract
    # is written after that file exists (REACHABLE-PLUGIN-NEXT-DESIGN §A4.4).
    if ! "$root/bin/python" -I -c 'from reach_agent.mcp_config import install_runtime_mcp_launcher; install_runtime_mcp_launcher(); from reach_agent.install_manifest import record_current; record_current()'; then
        print_error "The install manifest was not recorded. The new runtime is not in force."
        exit 1
    fi
    MANIFEST_RECORDED=1
}

# The daemon runs on the managed venv's python. Rebuilding that venv under a
# running daemon leaves it executing deleted code: on 2026-10-26 (Linux,
# b243) pid 12423 survived two venv rebuilds, its log stayed empty, and
# status was served by a process whose runtime no longer existed. Stop it
# immediately before the old tree is moved aside; `reachctl vibe wire-workspace` (run_vibe_setup)
# starts it again on the new runtime, and restarts a survivor by itself when
# the runtime identity it recorded no longer matches (reach_agent/cli.py).
# The pid files a Reachable daemon can have. Since 2026-12-04 it is ~/.reachable/run/reach-vibe.pid, directly in that
# folder (reach-core reach_agent/state.py runtime_dir). Older builds, which an upgrade still has to stop, used the
# platform's runtime folder: <runtime folder>/<name>/<name>.pid, <name> being reach-vibe (reach-agent before that).
managed_daemon_pidfiles() {
    local uid base name
    [[ -r "$HOME/.reachable/run/reach-vibe.pid" ]] && echo "$HOME/.reachable/run/reach-vibe.pid"
    uid="$(id -u)"
    for base in "${XDG_RUNTIME_DIR:-}" "/run/user/$uid" "/tmp/runtime-$uid" \
                "$HOME/.reachable/tmp/runtime-$uid" "$HOME/Library/Caches/TemporaryItems"; do
        [[ -n "$base" ]] || continue
        for name in reach-vibe reach-agent; do
            [[ -r "$base/$name/$name.pid" ]] && echo "$base/$name/$name.pid"
        done
    done
}

# The pids of the daemon that runs out of the managed runtime. A pid is taken only when the process is alive AND
# its command line runs out of the managed venv: a stale pid file whose pid another program has since reused is
# never signalled (the identity check dpkg's start-stop-daemon does with --exec).
managed_daemon_pids() {
    local file pid args
    local daemon_command_re='(^|[[:space:]])-m[[:space:]]+reach_agent([[:space:]]+-[^[:space:]]+)*[[:space:]]+_daemon([[:space:]]|$)'
    while IFS= read -r file; do
        [[ -n "$file" ]] || continue
        pid="$(tr -d '[:space:]' < "$file" 2>/dev/null || true)"
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        kill -0 "$pid" 2>/dev/null || continue
        args="$(ps -p "$pid" -o args= 2>/dev/null || true)"
        # The identity is the daemon command, as the product's own uninstall decides it
        # (`<python> -m reach_agent [options] _daemon ...`): on macOS the daemon runs under the framework Python and its
        # command line carries no path of the managed venv, so a venv-path match alone finds nothing there.
        if [[ "$args" == *"$HOME/.reachable/venv/"* || "$args" =~ $daemon_command_re ]]; then
            echo "$pid"
        fi
    done < <(managed_daemon_pidfiles) | sort -u
}

managed_daemon_alive() {
    local pid
    for pid in "$@"; do
        kill -0 "$pid" 2>/dev/null && return 0
    done
    return 1
}

# Wait until none of the pids is alive, at most $1 seconds. 0 when they are all gone.
managed_daemon_wait() {
    local seconds="$1" tries i
    shift
    tries=$((seconds * 5))
    for ((i = 0; i < tries; i++)); do
        managed_daemon_alive "$@" || return 0
        sleep 0.2
    done
    managed_daemon_alive "$@" && return 1
    return 0
}

# Stop the running daemon at the operating-system level, the way dpkg's start-stop-daemon does (--retry TERM/10/KILL/5):
# SIGTERM, wait, SIGKILL, wait, and say so loudly if it is still there. The installed runtime is NEVER asked to stop
# itself: an upgrade must not depend on the code it is replacing (a bug in the old release blocked every upgrade from
# it, b289 on a Linux user with no runtime folder, run 46043309009). The daemon leads its own process group, so the
# signal goes to the group and its scan workers stop with it.
stop_managed_daemon() {
    local pids=() pid pgid target targets=()
    while IFS= read -r pid; do
        [[ -n "$pid" ]] && pids+=("$pid")
    done < <(managed_daemon_pids)
    if [[ ${#pids[@]} -eq 0 ]]; then
        print_info "no running Reachable daemon found"
        return 0
    fi
    print_info "stopping the Reachable daemon (pid ${pids[*]}) before the runtime changes"
    for pid in "${pids[@]}"; do
        pgid="$(ps -p "$pid" -o pgid= 2>/dev/null | tr -d '[:space:]')"
        if [[ -n "$pgid" && "$pgid" == "$pid" ]]; then target="-$pgid"; else target="$pid"; fi
        targets+=("$target")
        kill -TERM -- "$target" 2>/dev/null || true
    done
    if ! managed_daemon_wait "${REACHABLE_DAEMON_STOP_TERM_SECONDS:-10}" "${pids[@]}"; then
        print_warn "the daemon did not stop after SIGTERM; sending SIGKILL"
        for target in "${targets[@]}"; do
            kill -KILL -- "$target" 2>/dev/null || true
        done
        if ! managed_daemon_wait "${REACHABLE_DAEMON_STOP_KILL_SECONDS:-5}" "${pids[@]}"; then
            print_error "the Reachable daemon (pid ${pids[*]}) refused to die; not replacing the runtime under it"
            print_info "Stop it (kill -9 ${pids[*]}) and rerun the installer."
            exit 1
        fi
    fi
}

run_pip_with_retries() {
    local label="$1"
    local max_attempts="$2"
    shift 2
    local display_label="$label"
    if [[ "$REACHABLE_INSTALLER_AGENT_SETUP" == "1" ]]; then
        case "$label" in
            "Installing hash-pinned dependencies") display_label="Installing runtime dependencies" ;;
            "Installing vendor wheels") display_label="Installing platform wheels" ;;
            "Installing REACHABLE wheel") display_label="Installing reachable" ;;
        esac
    fi

    mkdir -p "$REACHABLE_TMP_ROOT" "$REACHABLE_PIP_CACHE_DIR"

    local attempt
    local rc=0
    local attempt_log
    attempt_log="$(mktemp "$REACHABLE_TMP_ROOT/pip-install.XXXXXX")"

    for attempt in $(seq 1 "$max_attempts"); do
        if [[ "$max_attempts" -gt 1 ]]; then
            print_info "$display_label (attempt $attempt/$max_attempts)"
        else
            print_info "$display_label"
        fi

        : > "$attempt_log"
        set +e
        local started_at
        local elapsed
        started_at="$(epoch_seconds)"
        log_event "PIP start label=\"$label\" attempt=$attempt/$max_attempts"
        if [[ "$REACHABLE_PIP_VERBOSE" == "1" ]]; then
            PYTHONUNBUFFERED=1 \
                PIP_CONFIG_FILE="${REACHABLE_BUILD_VENV:-$HOME/.reachable/venv}/pip.conf" \
                PIP_CACHE_DIR="$REACHABLE_PIP_CACHE_DIR" \
                "$@" 2>&1 | tee "$attempt_log"
            rc=${PIPESTATUS[0]}
        else
            local pip_pid
            local now
            local next_progress
            next_progress=$((started_at + REACHABLE_INSTALL_PROGRESS_INTERVAL))
            PYTHONUNBUFFERED=1 \
                PIP_CONFIG_FILE="${REACHABLE_BUILD_VENV:-$HOME/.reachable/venv}/pip.conf" \
                PIP_CACHE_DIR="$REACHABLE_PIP_CACHE_DIR" \
                "$@" > "$attempt_log" 2>&1 &
            pip_pid=$!
            while jobs -pr | grep -qx "$pip_pid"; do
                sleep 1
                now="$(epoch_seconds)"
                if [[ "$REACHABLE_INSTALL_PROGRESS_INTERVAL" -gt 0 && "$now" -ge "$next_progress" ]]; then
                    elapsed=$((now - started_at))
                    print_info "$display_label still running (${elapsed}s elapsed; log: $INSTALL_LOG)"
                    log_event "PIP progress label=\"$label\" attempt=$attempt/$max_attempts elapsed=${elapsed}s"
                    next_progress=$((now + REACHABLE_INSTALL_PROGRESS_INTERVAL))
                fi
            done
            wait "$pip_pid"
            rc=$?
            if [[ -n "${INSTALL_LOG:-}" ]]; then
                {
                    echo ""
                    echo "=== pip output: $label attempt $attempt/$max_attempts rc=$rc ==="
                    cat "$attempt_log"
                } >> "$INSTALL_LOG"
            fi
        fi
        set -e
        elapsed=$(($(epoch_seconds) - started_at))
        log_event "PIP end label=\"$label\" attempt=$attempt/$max_attempts rc=$rc elapsed=${elapsed}s"

        if [[ $rc -eq 0 ]]; then
            return 0
        fi

        if [[ "$attempt" -lt "$max_attempts" ]]; then
            print_warn "$display_label failed with exit $rc; retrying in ${REACHABLE_DOWNLOAD_RETRY_DELAY} seconds"
            sleep "$REACHABLE_DOWNLOAD_RETRY_DELAY"
        fi
    done

    print_error "$display_label failed after $max_attempts attempts (exit $rc)"
    tail -30 "$attempt_log" | sed 's/^/    /'
    return "$rc"
}

PATH_CONFIG_TARGET=""
PATH_CONFIG_STATUS="unchanged"

_shell_rc_path() {
    local shell_name
    shell_name=$(basename "${SHELL:-}")
    case "$shell_name" in
        zsh)
            echo "$HOME/.zshrc"
            ;;
        bash)
            if [[ -f "$HOME/.bashrc" || ! -f "$HOME/.bash_profile" ]]; then
                echo "$HOME/.bashrc"
            else
                echo "$HOME/.bash_profile"
            fi
            ;;
        *)
            echo "$HOME/.profile"
            ;;
    esac
}

# The user's PATH gets a launcher folder that holds only `reachctl` and `reachable`, never the venv's own bin: the
# venv holds python3, pip and every tool Reachable installs, and with it on PATH they shadowed the user's own in every
# shell and project (found 2026-11-28). Reachable itself calls its venv by absolute path.
link_launchers() {
    local bin_dir="$HOME/.reachable/bin" venv_bin="$HOME/.reachable/venv/bin" name
    if [[ ! -x "$venv_bin/reachctl" ]]; then
        print_error "No reachctl in $venv_bin: the install did not produce the runtime"
        exit 1
    fi
    rm -rf "$bin_dir"
    mkdir -p "$bin_dir"
    for name in reachctl reachable; do
        if [[ -e "$venv_bin/$name" ]]; then
            ln -s "$venv_bin/$name" "$bin_dir/$name"
        fi
    done
}

configure_shell_path() {
    local reach_path="$HOME/.reachable/bin"
    local path_line='export PATH="$HOME/.reachable/bin:$PATH"'
    local old_path_line='export PATH="$HOME/.reachable/venv/bin:$PATH"'
    local marker_line="# Added by REACHABLE installer"
    local rc_file
    local path_count
    local tmp_file

    link_launchers
    case ":$PATH:" in
        *":$reach_path:"*) ;;
        *) export PATH="$reach_path:$PATH" ;;
    esac

    rc_file="$(_shell_rc_path)"
    PATH_CONFIG_TARGET="$rc_file"
    mkdir -p "$(dirname "$rc_file")"
    touch "$rc_file"

    path_count=$({ grep -Fx "$path_line" "$rc_file" 2>/dev/null || true; } | wc -l | tr -d ' ')
    if [[ "$path_count" == "1" ]] && ! grep -Fxq "$old_path_line" "$rc_file"; then
        PATH_CONFIG_STATUS="already-configured"
        return
    fi

    tmp_file=$(mktemp "${TMPDIR:-/tmp}/reachable-path.XXXXXX")
    awk -v marker="$marker_line" -v path_line="$path_line" -v old_line="$old_path_line" '
        $0 == marker { next }
        $0 == path_line { next }
        $0 == old_line { next }
        { print }
    ' "$rc_file" > "$tmp_file"
    cat "$tmp_file" > "$rc_file"
    rm -f "$tmp_file"

    {
        echo ""
        echo "$marker_line"
        echo "$path_line"
    } >> "$rc_file"
    PATH_CONFIG_STATUS="updated"
}

# -----------------------------------------------------------------------------
# Detect Environment
# -----------------------------------------------------------------------------
detect_environment() {
    print_step "Detecting environment"
    
    # OS
    OS=$(uname -s | tr '[:upper:]' '[:lower:]')
    case "$OS" in
        darwin) OS_NAME="macOS" ;;
        linux)  OS_NAME="Linux" ;;
        *)      print_error "Unsupported OS: $OS"; exit 1 ;;
    esac
    
    # Architecture
    ARCH=$(uname -m)
    case "$ARCH" in
        x86_64)  ARCH_NAME="x86_64" ;;
        aarch64) ARCH_NAME="ARM64" ;;
        arm64)   ARCH_NAME="ARM64" ;;
        *)       print_error "Unsupported architecture: $ARCH"; exit 1 ;;
    esac
    
    # Python version. Prefer an explicit PYTHON=... override, then modern
    # python3.x binaries, because macOS can leave /usr/bin/python3 on 3.9.
    if ! PY_BIN="$(resolve_python_bin)"; then
        refuse_unsupported_python
    fi
    
    # Check python3-venv is available (common missing package on Debian/Ubuntu ARM64)
    if ! "$PY_BIN" -c "import venv" 2>/dev/null; then
        print_error "python3-venv not available"
        if [[ "$OS" == "linux" ]]; then
            echo ""
            echo "  Fix (Debian/Ubuntu):"
            echo "    sudo apt install python3-venv python3-dev"
            echo ""
            echo "  Fix (RHEL/Fedora):"
            echo "    sudo dnf install python3-devel"
        fi
        exit 1
    fi
    
    PY_VERSION=$("$PY_BIN" -c "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}')")
    PY_MAJOR=$(echo "$PY_VERSION" | cut -d. -f1)
    PY_MINOR=$(echo "$PY_VERSION" | cut -d. -f2)
    PY_ARCH="$("$PY_BIN" -c "import platform; print(platform.machine())" 2>/dev/null || echo unknown)"
    
    if [[ "$PY_MAJOR" -lt 3 ]] || [[ "$PY_MAJOR" -eq 3 && "$PY_MINOR" -lt 11 ]]; then
        print_error "Python 3.11+ required (found $PY_VERSION)"
        exit 1
    fi

    if [[ "$OS" == "darwin" ]]; then
        HW_ARM64="$(sysctl -in hw.optional.arm64 2>/dev/null || echo 0)"
        PROC_TRANSLATED="$(sysctl -in sysctl.proc_translated 2>/dev/null || echo 0)"
        if [[ "$HW_ARM64" == "1" && "$PY_ARCH" == "x86_64" ]]; then
            print_warn "Intel/Rosetta Python detected on Apple Silicon: $PY_BIN"
            print_warn "REACHABLE ships universal2 wheels, but native Python is more reliable."
            print_warn "Recommended: install/use /opt/homebrew/bin/python3, then rerun the installer."
        elif [[ "$PROC_TRANSLATED" == "1" ]]; then
            print_warn "Installer appears to be running under Rosetta translation."
            print_warn "Recommended: rerun from a native ARM64 terminal with /opt/homebrew/bin/python3."
        fi
    fi
    
    PY_TAG="cp${PY_VERSION//./}"
    
    # Platform tag for wheel
    # macOS: universal2 fat binary (ARM64 + Intel)
    # Linux: native architecture tags
    if [[ "$OS" == "darwin" ]]; then
        # macOS universal2 wheels (ARM64 + Intel fat binary)
        PLATFORM_TAG="macosx_11_0_universal2"
    else
        # Linux
        if [[ "$ARCH" == "aarch64" ]]; then
            PLATFORM_TAG="linux_aarch64"
        else
            PLATFORM_TAG="linux_x86_64"
        fi
    fi
    
    WHEEL_FILE="reachable-${WHEEL_VERSION}-${PY_TAG}-${PY_TAG}-${PLATFORM_TAG}.whl"
    
    print_ok "OS:           $OS_NAME $ARCH_NAME"
    print_ok "Python:       $PY_VERSION ($PY_TAG)"
    print_ok "Wheel:        $WHEEL_FILE"
}

# -----------------------------------------------------------------------------
# Setup GitHub CLI
# -----------------------------------------------------------------------------
# No GitHub CLI or auth needed — reach-dist is public

# -----------------------------------------------------------------------------
# Refusals and confirmations
# -----------------------------------------------------------------------------
# Root is refused before any persistent change (installer test plan TP-D3: "root refused by default with an
# `--allow-root` override"). 2026-11-28: `sudo ./install.sh` ran to the end and left root-owned files in the user's
# ~/.reachable that the user's own later installs and the daemon could not update. A container that runs as root
# installs for root and says so with --allow-root.
refuse_root_unless_allowed() {
    local uid
    uid="$(id -u)"
    if [[ "$uid" != "0" ]]; then
        return 0
    fi
    if [[ "$ALLOW_ROOT" == true ]]; then
        print_warn "Running as root (--allow-root): installing for the root user into $HOME/.reachable"
        return 0
    fi
    print_error "Refusing to run as root: it would leave root-owned files in $HOME/.reachable that your user cannot update. Run it as your user, without sudo; a container that runs as root passes --allow-root. Nothing was changed."
    exit 2
}

# One place answers "is there a terminal to ask on" and asks it: curl | bash has the script on stdin, so both use
# /dev/tty (F-008). With no controlling terminal (CI, a plugin bootstrap, `ssh host cmd`) opening it fails.
installer_has_tty() {
    { : < /dev/tty; } 2>/dev/null
}

installer_ask_yes_no() {  # installer_ask_yes_no <question>; 0 on y/Y
    local reply
    read -p "  $1 [y/N] " -n 1 -r reply < /dev/tty
    echo ""
    [[ "$reply" =~ ^[Yy]$ ]]
}

# --clean deletes keys, scan history and the install record. 2026-11-28: it ran `rm -rf "$HOME/.reachable"` with no
# question. It now names what goes and needs a yes on a terminal, or --yes; with neither it refuses before the daemon
# is stopped or anything is removed.
confirm_clean_data() {
    local target="$HOME/.reachable" entry
    print_warn "--clean removes $target and everything in it:"
    for entry in "$target"/* "$target"/.[!.]*; do
        [[ -e "$entry" ]] || continue
        print_info "  $entry"
    done
    print_info "That includes saved keys and settings, scan history and the install record."
    print_info "Agent hooks and MCP entries that call Reachable are not removed; they do not work until this install finishes."
    if [[ "$ASSUME_YES" == true ]]; then
        print_info "--yes given: removing without asking."
        return 0
    fi
    if ! installer_has_tty; then
        print_error "--clean needs a yes and there is no terminal to ask. Pass --clean --yes to remove $target. Nothing was removed."
        exit 2
    fi
    if ! installer_ask_yes_no "Remove $target?"; then
        print_info "Clean install cancelled. Nothing was removed."
        exit 1
    fi
}

# -----------------------------------------------------------------------------
# Handle Existing Installation
# -----------------------------------------------------------------------------
handle_existing_install() {
    INSTALLED_VERSION=""
    BACKUP_DIR=""
    
    if INSTALLED_VERSION="$(managed_reachable_version)"; then
        print_step "Existing installation detected"
        print_info "Installed version: $INSTALLED_VERSION"
        print_info "Target version:    $WHEEL_VERSION"
        
        # Bundle install-only must recheck the signed bundle and locked wheel
        # install even when an older run left a same-version runtime behind.
        if [[ "$INSTALLED_VERSION" == "$WHEEL_VERSION" && -x "$HOME/.reachable/venv/bin/reachctl" && "$CLEAN_DATA" != true && "$INSTALL_ONLY" != true ]]; then
            # Version match is not enough. The venv python is a copied binary
            # tied to the CPython that created it. CI's setup-python can make
            # a stale copy start via LD_LIBRARY_PATH, then scan children die
            # without that path. Prove it under a clean env.
            if env -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH \
                 "$HOME/.reachable/venv/bin/python" -c 'import sys' >/dev/null 2>&1; then
                # "Already current" is a statement about the VERSION NUMBER. It
                # is not a statement about whether the install works, and this
                # branch used to say "verifying setup" while verifying nothing
                # that could catch a broken venv. Measured 2026-10-19 on macOS:
                # with yara-python removed and .vendor-stamp deleted -- the
                # exact state a b230 macOS install is in -- `--update` printed
                # "already current; verifying setup" and left every scan
                # refusing. The cross-version path is fine because it takes the
                # full install branch; this only bites a host broken AT the
                # latest version, which is precisely when someone runs --update
                # to repair it.
                #
                # So under --update the venv must now PROVE itself. The stamp is
                # the installer's own record of which vendor packages it placed,
                # so it is the honest thing to check against -- no guessing about
                # which platforms carry which native wheel.
                if [[ "$UPDATE_MODE" == true ]] \
                   && ! _managed_venv_proves_itself; then
                    print_warn "runtime reports $INSTALLED_VERSION but does not pass verification; reinstalling in place"
                else
                    SKIP_RUNTIME_INSTALL=true
                    if [[ "$REACHABLE_INSTALLER_AGENT_SETUP" == "1" ]]; then
                        print_ok "reachable runtime is already current; venv verified"
                    else
                        print_ok "REACHABLE runtime is already current; venv verified"
                    fi
                    return
                fi
            else
                print_warn "existing venv python cannot start on this interpreter; rebuilding"
            fi
            stop_managed_daemon
            rm -rf "$HOME/.reachable/venv"
        fi

        if [[ "$UPDATE_MODE" == true ]]; then
            # Updates are in-place. Runtime assets such as scanner DBs, tools,
            # and venvs are reproducible and must not be copied into timestamped
            # backups; Grype alone is ~1.7GB.
            print_info "Update mode: preserving data in place; no backup copy created"
            # AI caches are kept. Every ai-cache.db entry is keyed on its prompt
            # hash and model, so a changed prompt or model misses on its own, and
            # init_schema() wipes on an AI_CACHE_SCHEMA_VERSION_INT bump. The
            # update used to delete every repo's ai-cache.db and
            # ai-discovery.json, so each plugin setup re-billed all AI work on
            # every scanned repo (2026-11-30).
        elif [[ "$CLEAN_DATA" == false ]]; then
            # Fresh install mode without --clean - warn user
            echo ""
            print_warn "REACHABLE is already installed (v$INSTALLED_VERSION)"
            echo ""
            echo -e "  ${BOLD}Options:${NC}"
            echo "    • To upgrade (keeps data):    curl ... | bash -s -- --update"
            echo "    • To clean install (beta):    curl ... | bash -s -- --clean"
            echo ""
            echo -e "  ${YELLOW}⚠ Beta Notice:${NC} During beta, we recommend --clean to avoid"
            echo "    database compatibility issues between versions."
            echo ""
            
            # No terminal to ask (CI, a plugin bootstrap, `ssh host cmd`): refuse
            # by name before anything changes. Until 2026-11-02 the read below ran
            # regardless and bash died on "/dev/tty: No such device or address"
            # (reach-core G24 run 41470868277, G15 run 41484582820).
            if ! installer_has_tty; then
                print_error "REACHABLE v$INSTALLED_VERSION is already installed and there is no terminal to ask."
                print_info "Pass --update to upgrade it (keeps data) or --clean --yes to remove its data and reinstall. Nothing was changed."
                exit 2
            fi
            # F-008: read from /dev/tty so prompts work inside curl | bash (CWE-676)
            if ! installer_ask_yes_no "Continue with upgrade (keeps data)?"; then
                # Non-zero: nothing was installed, and a caller (the plugin
                # bootstrap) must not read a declined upgrade as a finished one.
                print_info "Installation cancelled. Nothing was changed."
                exit 1
            fi
            UPDATE_MODE=true
        fi
    fi
    
    # Handle --clean flag
    if [[ "$CLEAN_DATA" == true ]] && [[ -d "$HOME/.reachable" ]]; then
        local refresh_install_log=false
        if [[ -n "${INSTALL_LOG:-}" && "$INSTALL_LOG" == "$HOME/.reachable/"* ]]; then
            refresh_install_log=true
        fi
        confirm_clean_data
        print_step "Removing existing data (--clean)"
        stop_managed_daemon
        rm -rf "$HOME/.reachable"
        if [[ "$refresh_install_log" == true ]]; then
            setup_install_log
        fi
        print_ok "Removed ~/.reachable"
    fi
}

# -----------------------------------------------------------------------------
# Release trust root
# -----------------------------------------------------------------------------
# cosign is OUT of the install path (docs/design/INSTALLER-ATTESTATION.md,
# items 8 + 10.1). It stays in CI — every release still ships .cosign.bundle
# sidecars and verify-wheel.sh remains the manual audit path — but nothing
# here downloads, installs, or consults it. What authenticates a release is
# the dual-signed manifest:
#
#   this pinned fingerprint  ->  root-signed key-list.json
#                              ->  reachable-signed-manifest.json
#                                 (all_of[release-ecdsa-p384,
#                                        release-mldsa-87])
#                              ->  sha384 of every artifact in it
#
# The fingerprint is SHA-384 over the enrolled ROOT public keys. It changes
# only if the root set changes — a new release signing key is a key-list
# version, not a re-pin. A mismatch is never routine: treat it as compromise.
REACHABLE_ROOT_FINGERPRINT='kvQtc1UxbGgVbWqY9c2LJhmu1LPkiZrUToBo2rhf3/LWnMFn7UIZuI0HilEmrvIC'

# Verifies what the host's own openssl can: the P-384 root signature on the
# key list and the P-384 manifest signature. That is half of each all_of
# policy — enough to authenticate the channel through which the ML-DSA
# verifier (cryptography) then arrives hash-pinned, which is exactly the
# bootstrap the design's §7.2 names. The FULL all_of check runs after, in
# verify_release_manifest.py, and nothing below trusts this half alone.
_bootstrap_openssl_verify() {
    # Runs in the download dir. Writes .trust/ files, prints nothing on
    # success. Returns nonzero on any failure.
    "$PY_BIN" - "$REACHABLE_ROOT_FINGERPRINT" <<'BOOTSTRAP_PY'
import base64, hashlib, json, pathlib, shutil, subprocess, sys

fingerprint = sys.argv[1]
d = pathlib.Path(".")
t = d / ".trust"
t.mkdir(exist_ok=True)

def die(msg):
    print(f"bootstrap verify: {msg}", file=sys.stderr)
    sys.exit(2)

if not shutil.which("openssl"):
    die("openssl not found — cannot verify the P-384 signature half (no verifier obtainable)")

kl_raw = (d / "key-list.json").read_bytes()
kl = json.loads(kl_raw)
# RECOMPUTE the fingerprint from the root keys this list names; never compare
# the list's own claim. Comparing the claimed field let any key list that
# copied the published string pass, signed by whatever roots it named. Same
# rule as reachable/artifacts/key_list.py::load_and_verify.
ROOT_ROLES = ("root-ecdsa-p384", "root-mldsa-87")
roots = [k for k in kl.get("keys") or [] if k.get("role") in ROOT_ROLES]
if not roots:
    die("key list names no root keys")
root_digests = sorted(hashlib.sha384(base64.b64decode(k["pubkey"])).hexdigest() for k in roots)
recomputed = base64.b64encode(
    hashlib.sha384("\n".join(root_digests).encode("ascii")).digest()).decode("ascii")
if recomputed != fingerprint:
    die("key-list root keys do not match the pinned fingerprint")
if kl.get("root_fingerprint") != recomputed:
    die("key-list states a root fingerprint that does not match its own keys")

def der_int(x):
    b = x.to_bytes((x.bit_length() + 7) // 8 or 1, "big")
    if b[0] & 0x80:
        b = b"\x00" + b
    return b"\x02" + bytes([len(b)]) + b

def raw_to_der(sig):
    half = len(sig) // 2
    body = der_int(int.from_bytes(sig[:half], "big")) + \
           der_int(int.from_bytes(sig[half:], "big"))
    return b"\x30" + bytes([len(body)]) + body

def pem_from_spki_b64(b64):
    der = base64.b64decode(b64)
    return ("-----BEGIN PUBLIC KEY-----\n"
            + base64.b64encode(der).decode()
            + "\n-----END PUBLIC KEY-----\n")

def openssl_verify(pub_pem, sig_der, msg):
    p = t / "pub.pem"; s = t / "sig.der"
    p.write_text(pub_pem); s.write_bytes(sig_der)
    r = subprocess.run(
        ["openssl", "dgst", "-sha384", "-verify", str(p), "-signature", str(s), msg],
        capture_output=True)
    return r.returncode == 0

# 1. At least one P-384 root signature must verify over the key list.
roots_p384 = [k for k in kl["keys"] if k["role"] == "root-ecdsa-p384"]
ok = False
for k in roots_p384:
    sig_path = d / f"key-list.{k['key_id']}.sig"
    if not sig_path.is_file():
        continue
    sig = sig_path.read_bytes()
    if len(sig) in (96, 64, 132) and sig[0] != 0x30:
        sig = raw_to_der(sig)
    if openssl_verify(pem_from_spki_b64(k["pubkey"]), sig, "key-list.json"):
        ok = True
        break
if not ok:
    die("no P-384 root signature verifies the key list")

# 2. The release P-384 signature must verify over the manifest.
rel = [k for k in kl["keys"] if k["role"] == "release-ecdsa-p384"]
if not rel:
    die("key list names no release-ecdsa-p384 key")
mf_sig = (d / "reachable-signed-manifest.json.p384.sig").read_bytes()
if not openssl_verify(pem_from_spki_b64(rel[0]["pubkey"]), mf_sig,
                      "reachable-signed-manifest.json"):
    die("release manifest P-384 signature does not verify")

# 3. The manifest now authenticates digests: the verifier script and
#    constraints.txt must match before either is trusted.
manifest = json.loads((d / "reachable-signed-manifest.json").read_text())
digests = {a["name"]: a["sha384"] for a in manifest["artifacts"]}
for name in ("verify_release_manifest.py", "constraints.txt"):
    want = digests.get(name)
    if want is None:
        die(f"{name} is not bound by the manifest")
    got = hashlib.sha384((d / name).read_bytes()).hexdigest()
    if got != want:
        die(f"sha384 mismatch on {name}")
BOOTSTRAP_PY
}


# The current-release statement (§13.8): both release signatures over
# reachable-latest.json, from the key list the full gate just verified; the
# statement names this version and this manifest. No expiry (beta decision).
# Runs in the download dir with the verifier venv's python ($VERIFIER_PY), which
# has `cryptography` for ML-DSA.
verify_current_release_statement() {
    local want_version="$1"
    "${VERIFIER_PY:?verifier venv not prepared}" - "$want_version" <<'LATEST_PY'
import base64, hashlib, json, pathlib, subprocess, sys, tempfile

want = sys.argv[1]
d = pathlib.Path(".")

def die(msg):
    print(f"current-release statement: {msg}", file=sys.stderr)
    print("  The install was stopped before anything was written.", file=sys.stderr)
    sys.exit(2)

kl = json.loads((d / "key-list.json").read_text())
keys = {k["role"]: k for k in kl["keys"]}
for role in ("release-ecdsa-p384", "release-mldsa-87"):
    if role not in keys:
        die(f"key list names no {role} key")

def pem(spki_b64):
    return "-----BEGIN PUBLIC KEY-----\n" + spki_b64 + "\n-----END PUBLIC KEY-----\n"

with tempfile.TemporaryDirectory() as tmp:
    pub = pathlib.Path(tmp) / "p384.pem"
    pub.write_text(pem(keys["release-ecdsa-p384"]["pubkey"]))
    r = subprocess.run(["openssl", "dgst", "-sha384", "-verify", str(pub),
                        "-signature", "reachable-latest.json.p384.sig", "reachable-latest.json"],
                       capture_output=True)
    if r.returncode != 0:
        die("P-384 release signature does not verify over reachable-latest.json")

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import serialization
mldsa = serialization.load_pem_public_key(pem(keys["release-mldsa-87"]["pubkey"]).encode())
try:
    mldsa.verify((d / "reachable-latest.json.mldsa87.sig").read_bytes(), (d / "reachable-latest.json").read_bytes())
except InvalidSignature:
    die("ML-DSA-87 release signature does not verify over reachable-latest.json")

st = json.loads((d / "reachable-latest.json").read_text())
if st.get("schema") != "sthenos.reachable.latest/1":
    die(f"unknown statement schema {st.get('schema')!r}")
if st.get("version") != want:
    die(f"the signed statement names {st.get('version')!r} as current, not {want!r}: the "
        "advertised version is not the one the release signers vouch for")
got = hashlib.sha384((d / "reachable-signed-manifest.json").read_bytes()).hexdigest()
if st.get("manifest_sha384") != got:
    die("the statement is for a different manifest than the one verified")
LATEST_PY
}


# -----------------------------------------------------------------------------
# Download & Install
# -----------------------------------------------------------------------------
download_and_install() {
    if [[ "$SKIP_RUNTIME_INSTALL" == true ]]; then
        return
    fi

    # Build beside the command path. A killed earlier upgrade is put back first, and a half-built venv.new is
    # not a runtime, so it goes away before this build starts.
    REACHABLE_BUILD_VENV="$HOME/.reachable/venv.new"
    recover_interrupted_upgrade
    discard_incoming_runtime

    # If local wheel provided, use it directly
    if [[ -n "$LOCAL_WHEEL" ]]; then
        print_step "Installing from local wheel"
        
        if [[ ! -f "$LOCAL_WHEEL" ]]; then
            print_error "Wheel file not found: $LOCAL_WHEEL"
            exit 1
        fi
        
        print_info "File: $LOCAL_WHEEL"
        
        if managed_reachable_version >/dev/null 2>&1; then
            print_step "Replacing the previous installation"
            print_info "The current runtime stays in place until the new reachctl runs."
        fi
        
        # Install into venv.new. The command path is still the existing venv.
        print_step "Installing reachable"
        if ! "$PY_BIN" -m venv "$REACHABLE_BUILD_VENV" 2>&1; then
            print_error "Failed to create virtual environment"
            discard_incoming_runtime
            exit 1
        fi
        configure_venv_pip_config "$REACHABLE_BUILD_VENV"
        # No `pip install --upgrade pip`: it was the one unpinned download from the index, run before the hash-pinned
        # installs (2026-11-28 review, I-8). The venv's own pip (CPython 3.11+ ships 22.3 or newer) installs
        # `--require-hashes -r`, as the air-gap bundle path always has. test-installer-no-pip-upgrade.sh.

        # Install vendor wheels if present (pre-compiled C extensions).
        # These are C packages (ruamel.yaml.clib, psutil, yara-python) built in CI
        # for this exact Python version + platform.
        #
        # Strategy: rename vendor wheels from linux_* tags to manylinux_2_17_*
        # so pip's --find-links resolver recognises them.  Then install the main
        # wheel with --find-links pointing at the vendor dir.  pip resolves
        # vendor deps from the local directory and never attempts a source build.
        WHEEL_DIR=$(dirname "$LOCAL_WHEEL")
        HAS_VENDOR=false
        VENDOR_FIND_LINKS=""
        if [[ -d "$WHEEL_DIR/vendor" ]] && ls "$WHEEL_DIR/vendor"/*.whl 1>/dev/null 2>&1; then
            print_ok "Preparing vendor wheels from $WHEEL_DIR/vendor/"
            _retag_vendor_wheels "$WHEEL_DIR/vendor"
            VENDOR_FIND_LINKS="--find-links $WHEEL_DIR/vendor/"
            HAS_VENDOR=true
        fi

        # ── Pre-install vendor wheels ──────────────────────────────────────
        # Vendor wheels contain C extensions (yara-python, psutil, ruamel-yaml-clib)
        # built in CI.  Some are deps of guarddog, not reachable — so --find-links
        # alone won't install them.  Install ALL vendor wheels explicitly first.
        if [[ "$HAS_VENDOR" == true ]]; then
            # F-009b: vendor wheel install failure is meaningful — do not swallow (CWE-755)
            # Intentional word-splitting: one argument per package name.
            # shellcheck disable=SC2046
            if ! run_pip_with_retries "Installing vendor wheels" "$REACHABLE_PIP_ATTEMPTS" \
                "$REACHABLE_BUILD_VENV/bin/python" -u -m pip install \
                    --no-deps --force-reinstall --no-index \
                    --find-links "$WHEEL_DIR/vendor/" \
                    $(_vendor_package_names "$WHEEL_DIR/vendor"); then
                print_error "Vendor wheel install failed — aborting"
                discard_incoming_runtime
                exit 1
            fi
            _verify_vendor_wheels_import "$WHEEL_DIR/vendor"
        fi

        # Install the main wheel.  --find-links lets pip resolve any remaining
        # dependencies; --only-binary for each vendor package prevents fallback
        # to source builds when no compiler is present.
        # Intentional word-splitting for optional pip flags.
        # shellcheck disable=SC2086,SC2046
        if ! run_pip_with_retries "Installing REACHABLE wheel dependencies" "$REACHABLE_PIP_ATTEMPTS" \
            "$REACHABLE_BUILD_VENV/bin/python" -u -m pip install \
            $VENDOR_FIND_LINKS \
            $(_vendor_only_binary_flags "$WHEEL_DIR/vendor") \
            "$LOCAL_WHEEL"; then
            if [[ "$HAS_VENDOR" == true ]]; then
                echo ""
                print_error "Vendor wheels were pre-installed but pip still failed."
                print_error "Report to: info@sthenosec.com"
            fi
            discard_incoming_runtime
            exit 1
        fi
        print_ok "Installation complete"
        publish_incoming_runtime
        # Write venv-initialized stamp for local wheel path
        if [[ "$HAS_VENDOR" == true ]]; then
            STAMP="$HOME/.reachable/venv/.vendor-stamp"
            : > "$STAMP"
            for whl in "$WHEEL_DIR/vendor"/*.whl; do
                [[ -f "$whl" ]] || continue
                pkg=$(basename "$whl" | sed 's/-[0-9].*//' | tr '[:upper:]' '[:lower:]' | tr '_' '-')
                echo "$pkg" >> "$STAMP"
            done
            keep_vendor_wheels "$WHEEL_DIR/vendor"
        fi
        if [[ -n "${GITHUB_PATH:-}" ]]; then
            # F-009c: idempotent — don't double-append on re-runs (CWE-426)
            grep -qxF "$HOME/.reachable/venv/bin" "$GITHUB_PATH" 2>/dev/null \
                || echo "$HOME/.reachable/venv/bin" >> "$GITHUB_PATH"
            grep -qxF "$HOME/.reachable/tools/bin" "$GITHUB_PATH" 2>/dev/null \
                || echo "$HOME/.reachable/tools/bin" >> "$GITHUB_PATH"
        fi
        configure_shell_path
        return
    fi
    
    # Remote/candidate install - download signed artifacts
    print_step "Downloading wheel"
    
    mkdir -p "$REACHABLE_TMP_ROOT"
    DOWNLOAD_DIR=$(mktemp -d "$REACHABLE_TMP_ROOT/install.XXXXXX")
    cd "$DOWNLOAD_DIR"
    
    if [[ -n "${REACHABLE_DIST_ROOT:-}" ]]; then
        print_info "Candidate dist root: $REACHABLE_DIST_ROOT"
    elif [[ -n "${REACHABLE_DIST_BASE_URL:-}" ]]; then
        print_info "Candidate dist base URL: ${REACHABLE_DIST_BASE_URL%/}"
    else
        print_info "Repository: github.com/$REPO"
        print_info "Release:    $RELEASE_TAG"
    fi
    print_info "File:       $WHEEL_FILE"
    
    if ! download_dist_artifact "Downloading REACHABLE wheel" "$WHEEL_FILE" "$WHEEL_FILE"; then
        print_error "Download failed"
        echo ""
        echo "  Source: $(dist_artifact_source "$WHEEL_FILE")"
        echo "  Possible causes:"
        echo "    • Release $RELEASE_TAG not yet available"
        echo "    • Wheel for Python $PY_VERSION / $PLATFORM_TAG not available"
        echo ""
        echo "  Contact: info@sthenosec.com"
        exit 1
    fi
    
    print_ok "Downloaded successfully"

    # ── Release manifest verification (replaces cosign; see the trust-root
    #    comment block above). One manifest binds every artifact by SHA-384
    #    and carries both KMS signatures; the key list that authenticates
    #    those signatures is itself root-signed and chains to the pinned
    #    fingerprint. Any failure is a hard stop — no flag bypasses it.
    print_step "Verifying release"

    for f in key-list.json \
             reachable-signed-manifest.json \
             reachable-signed-manifest.json.p384.sig \
             reachable-signed-manifest.json.mldsa87.sig \
             verify_release_manifest.py \
             constraints.txt; do
        if ! download_dist_artifact "Downloading $f" "$f" "$f"; then
            print_error "Could not fetch $f — aborting (supply chain risk)"
            print_info "Source: $(dist_artifact_source "$f")"
            print_info "Every release MUST publish the signed manifest, the key list that"
            print_info "authenticates it, and the verifier. If missing, the release may"
            print_info "be compromised."
            exit 1
        fi
    done

    # Root signatures are named key-list.<key_id>.sig; enumerate them from the
    # key list itself so a rotated or added root needs no installer change.
    KEY_SIGS=()
    while IFS= read -r sig_name; do
        [[ -n "$sig_name" ]] || continue
        if ! download_dist_artifact "Downloading $sig_name" "$sig_name" "$sig_name"; then
            print_error "Could not fetch $sig_name — aborting (supply chain risk)"
            exit 1
        fi
        KEY_SIGS+=("$sig_name")
    done < <("$PY_BIN" -c '
import json
doc = json.load(open("key-list.json"))
print("\n".join(
    "key-list." + k["key_id"] + ".sig"
    for k in doc["keys"] if k["role"].startswith("root")))
')
    if [[ ${#KEY_SIGS[@]} -eq 0 ]]; then
        print_error "key-list.json names no root signatures — aborting"
        exit 1
    fi

    # Vendor wheels: fetched now so the manifest check covers the archive too.
    #
    # This was `if [[ "$OS" == "linux" ]]` until 2026-10-19, and $OS is "darwin"
    # on a Mac, so macOS never fetched the archive. release.yml has published
    # vendor-cp3XX-macosx_universal2.tar.gz since 3230df97 (2026-10-18) and the
    # installer still ignored it: measured on a clean b230 install through the
    # public one-liner, macOS + Python 3.14 ended with no yara-python, guarddog
    # unimportable, and every `reachctl scan` refusing to start.
    #
    # The archive's own name differs from $PLATFORM_TAG on macOS -- the wheel is
    # tagged macosx_11_0_universal2, the vendor archive is macosx_universal2
    # (release.yml:499) -- so lifting the OS gate alone would have 404'd and
    # fallen into the same silence.
    VENDOR_PLATFORM_TAG="$PLATFORM_TAG"
    if [[ "$OS" == "darwin" ]]; then
        VENDOR_PLATFORM_TAG="macosx_universal2"
    fi

    HAS_VENDOR_REMOTE=false
    VENDOR_ARCHIVE="vendor-${PY_TAG}-${VENDOR_PLATFORM_TAG}.tar.gz"
    if bundle_mode_enabled; then
        # The bundle's wheelhouse carries the whole binary closure for this
        # platform, side installs included, so there is no separate archive.
        print_info "Air-gap bundle: binaries come from its wheelhouse"
    elif download_dist_artifact "Downloading vendor wheels" "$VENDOR_ARCHIVE" "$VENDOR_ARCHIVE"; then
        HAS_VENDOR_REMOTE=true
    else
        # Not optional, and not survivable. The archive carries yara-python,
        # which guarddog imports unconditionally and which publishes no cp314
        # wheel on any platform; without it preflight records guarddog as a
        # failure and the scanner refuses to start. Continuing here produced an
        # install that looked successful and could not scan -- the failure has
        # to land at install time, where the cause is still on screen.
        print_error "Vendor wheels missing for this platform: $VENDOR_ARCHIVE"
        print_error "Expected in release $WHEEL_VERSION. Report to: info@sthenosec.com"
        exit 1
    fi

    # P-384 half via the host's own openssl: authenticates the key list, the
    # manifest, and through it the digests of the verifier and constraints.
    if ! _bootstrap_openssl_verify; then
        print_error "Release verification FAILED — aborting"
        print_info "The manifest or key list was not signed by Sthenos Security, or was"
        print_info "tampered with in transit. Do NOT retry against a different mirror"
        print_info "unless you trust it — and if this persists, report to info@sthenosec.com"
        exit 1
    fi
    print_ok "P-384 signature verified (openssl)"

    # ── Every check finishes BEFORE the existing install is touched.
    #    Until 2026-11-02 the steps below ran after "Removing previous
    #    installation" and inside the freshly rebuilt ~/.reachable/venv: the
    #    P-384 bootstrap check above covers the key list, the manifest and the
    #    verifier/constraints digests, but the wheel and vendor digests and the
    #    ML-DSA-87 signature were only checked afterwards. A tampered upgrade
    #    (substituted or truncated wheel, corrupted ML-DSA signature) was
    #    refused AND left the customer with no working install (reach-core G24
    #    run 41474869418: "refused, but the 1.0.0b258 install is gone").
    #    The verifier now lives in its own throwaway venv; the managed venv is
    #    changed only once the release is proven.
    mkdir -p "$REACHABLE_TMP_ROOT"
    VERIFY_VENV="$(mktemp -d "$REACHABLE_TMP_ROOT/verify-venv.XXXXXX")"
    trap 'rm -rf "$VERIFY_VENV"' EXIT
    if ! "$PY_BIN" -m venv "$VERIFY_VENV" 2>&1; then
        print_error "Failed to create the signature verifier's virtual environment"
        if [[ "$OS" == "linux" ]]; then
            echo "  Try: sudo apt install python3-venv python3-dev"
        fi
        exit 1
    fi
    VERIFIER_PY="$VERIFY_VENV/bin/python"
    configure_venv_pip_config "$VERIFY_VENV"
    # No `pip install --upgrade pip`: it was the one unpinned download from the index, run before the hash-pinned
    # installs (2026-11-28 review, I-8). The venv's own pip (CPython 3.11+ ships 22.3 or newer) installs
    # `--require-hashes -r`, as the air-gap bundle path always has. test-installer-no-pip-upgrade.sh.

    # constraints.txt was fetched with the trust artifacts and its sha384 was
    # already checked against the manifest by _bootstrap_openssl_verify. Its
    # hashes now authenticate everything pip touches.
    CONSTRAINTS_FLAG=""
    if ! grep -q "\-\-hash=" constraints.txt 2>/dev/null; then
        print_error "constraints.txt is not hash-pinned — aborting (supply chain risk)"
        print_info "Every dependency entry MUST include --hash."
        exit 1
    fi

    # The full all_of verification needs `cryptography` (ML-DSA-87 has no
    # openssl path). Install it hash-pinned from the manifest-authenticated
    # constraints — the P-384-authenticated channel delivering the ML-DSA
    # verifier, exactly the bootstrap §7.2 describes. No cryptography, no
    # install: §5.4 says a host that cannot verify hard-stops.
    #
    # As a REQUIREMENTS file cut from those constraints, not `-c constraints.txt
    # cryptography`: pip before 26 ignores hashes in a constraints file and
    # refuses the unpinned name in --require-hashes mode. A bundle install
    # keeps the enclave image's own pip (no upgrade without an index), so the
    # constraints form failed every air-gap install. If cryptography ever
    # gains a dependency not listed here, pip stops on its missing hash.
    write_verifier_requirements constraints.txt > verifier-requirements.txt
    if ! grep -q "^cryptography==" verifier-requirements.txt; then
        print_error "constraints.txt pins no cryptography — cannot install the signature verifier"
        exit 1
    fi
    if ! run_pip_with_retries "Installing signature verifier" "$REACHABLE_PIP_ATTEMPTS" \
        "$VERIFIER_PY" -u -m pip install \
            --require-hashes -r verifier-requirements.txt; then
        print_error "Could not install the signature verifier — aborting"
        print_info "A host that cannot verify a required signature hard-stops."
        exit 1
    fi

    # FULL verification: every root signature on the key list, both release
    # signatures on the manifest, and the sha384 of every artifact we will
    # act on. This is the gate — nothing above it was trusted alone.
    VERIFY_ARTIFACTS=("$WHEEL_FILE" constraints.txt)
    if [[ "$HAS_VENDOR_REMOTE" == true ]]; then
        VERIFY_ARTIFACTS+=("$VENDOR_ARCHIVE")
    fi
    VERIFY_ARGS=(
        --expected-fingerprint "$REACHABLE_ROOT_FINGERPRINT"
        --key-list key-list.json
        --manifest reachable-signed-manifest.json
        --manifest-sig reachable-signed-manifest.json.p384.sig
        --manifest-sig reachable-signed-manifest.json.mldsa87.sig
        --expected-channel "$INSTALL_CHANNEL"
    )
    for s in "${KEY_SIGS[@]}"; do
        VERIFY_ARGS+=(--key-sig "$s")
    done
    if bundle_mode_enabled; then
        # The bundle manifest binds the WHOLE tree: every file by relative
        # path, nothing unlisted, and only for the air-gap bundle's scope.
        VERIFY_ARGS+=(--artifact-root "$REACHABLE_AIRGAP_BUNDLE_ROOT" --expected-scope "$BUNDLE_SCOPE")
    else
        for a in "${VERIFY_ARTIFACTS[@]}"; do
            VERIFY_ARGS+=(--artifact "$a")
        done
    fi
    if ! "$VERIFIER_PY" verify_release_manifest.py "${VERIFY_ARGS[@]}"; then
        print_error "Release verification FAILED — aborting"
        print_info "The release was not signed by both Sthenos Security release keys, or"
        print_info "an artifact does not match the signed manifest. Report to"
        print_info "info@sthenosec.com if this persists."
        exit 1
    fi
    print_ok "Release verified (P-384 + ML-DSA-87, manifest bound)"

    # ── The version came from an unsigned pointer: the release must say, under
    #    both release keys, that it is current (INSTALLER-ATTESTATION §13.8).
    #    Everything above proves the artifacts are b<N>'s; nothing above proves
    #    b<N> is the version we should be installing. latest.json is built by
    #    reach-cloud from the GitHub API and nobody signs it, so a rewritten
    #    pointer could steer a fresh machine to an older, genuinely signed
    #    release. The statement does not expire (beta decision, §13.8): it
    #    proves the release signers made the "current" claim and binds it to
    #    this manifest; a release from before b248 has none and can never be
    #    "latest". An explicit --version is the user's own choice and is not
    #    checked against "current". Not a fallback: a missing or foreign
    #    statement stops the install by name.
    if [[ "$VERSION_FROM_LATEST_POINTER" == true ]]; then
        for f in reachable-latest.json reachable-latest.json.p384.sig reachable-latest.json.mldsa87.sig; do
            if ! download_dist_artifact "Downloading $f" "$f" "$f"; then
                print_error "Could not fetch $f — aborting"
                print_info "Every release since 1.0.0b248 publishes a signed statement that it is the"
                print_info "current release. Its absence means the version advertised by"
                print_info "${LATEST_MANIFEST_URL} is not one the release signers vouch for today."
                print_info "Pin a version you have chosen yourself: --version <version>"
                exit 1
            fi
        done
        if ! verify_current_release_statement "$VERSION"; then
            exit 1
        fi
        print_ok "Release is the current one (signed statement)"
    fi

    rm -rf "$VERIFY_VENV"
    trap - EXIT


    if managed_reachable_version >/dev/null 2>&1; then
        print_step "Replacing the previous installation"
        print_info "The current runtime stays in place until the new reachctl runs."
    fi

    # Install into venv.new. The command path is still the existing venv.
    if [[ "$REACHABLE_INSTALLER_AGENT_SETUP" == "1" ]]; then
        print_step "Installing reachable v$VERSION"
    else
        print_step "Installing REACHABLE v$VERSION"
    fi
    if ! "$PY_BIN" -m venv "$REACHABLE_BUILD_VENV" 2>&1; then
        print_error "Failed to create virtual environment"
        if [[ "$OS" == "linux" ]]; then
            echo "  Try: sudo apt install python3-venv python3-dev"
        fi
        discard_incoming_runtime
        exit 1
    fi
    configure_venv_pip_config "$REACHABLE_BUILD_VENV"
    # No `pip install --upgrade pip`: it was the one unpinned download from the index, run before the hash-pinned
    # installs (2026-11-28 review, I-8). The venv's own pip (CPython 3.11+ ships 22.3 or newer) installs
    # `--require-hashes -r`, as the air-gap bundle path always has. test-installer-no-pip-upgrade.sh.

    CONSTRAINTS_MODE="hash"
    print_ok "Dependency constraints verified (hash-pinned, manifest-bound)"

    # Vendor archive was downloaded with the trust artifacts and its sha384
    # verified against the manifest above. Unpack it.
    if [[ "$HAS_VENDOR_REMOTE" == true ]]; then
        mkdir -p vendor/
        tar xzf "$VENDOR_ARCHIVE" -C vendor/
        if ls vendor/*.whl 1>/dev/null 2>&1; then
            _retag_vendor_wheels vendor/
            print_ok "Vendor wheels prepared (built and signed in CI)"
        else
            # An archive that unpacks to no wheels is a broken release, not a
            # platform without vendor wheels. Flipping HAS_VENDOR_REMOTE back
            # to false here is the same silence the OS gate above produced.
            print_error "Vendor archive $VENDOR_ARCHIVE contains no wheels — aborting"
            discard_incoming_runtime
            exit 1
        fi
    fi

    # ── Pre-install vendor wheels ──────────────────────────────────────────
    # Vendor wheels contain C extensions (yara-python, psutil, ruamel-yaml-clib)
    # built in CI.  Some are deps of guarddog, not reachable — so --find-links
    # alone won't install them (pip only resolves deps of the main package).
    # Install ALL vendor wheels explicitly first, then install the main wheel.
    if [[ "$HAS_VENDOR_REMOTE" == true ]]; then
        # F-009b: vendor wheel install failure is meaningful — do not swallow (CWE-755)
        # Intentional word-splitting: one argument per package name.
        # shellcheck disable=SC2046
        if ! run_pip_with_retries "Installing vendor wheels" "$REACHABLE_PIP_ATTEMPTS" \
            "$REACHABLE_BUILD_VENV/bin/python" -u -m pip install \
                --no-deps --force-reinstall --no-index \
                --find-links vendor/ \
                $(_vendor_package_names vendor); then
            print_error "Vendor wheel install failed — aborting"
            discard_incoming_runtime
            exit 1
        fi
        _verify_vendor_wheels_import vendor/
    fi

    # Hash-checking mode applies to every requirement being installed. The
    # Reachable wheel is a local, already manifest-verified artifact, so
    # install dependencies from constraints first, then install the wheel with
    # --no-deps. This keeps dependency artifact hashes enforced without making
    # pip demand a second hash line for the local wheel path.
    if bundle_mode_enabled; then
        # The signed lock IS the full closure -- Reachable, its dependencies and
        # the side installs -- every entry pinned and hashed. --no-deps because
        # the lock is complete (the builder proved it resolves); letting pip
        # re-resolve breaks on 3.14, where guarddog declares pygit2<1.19.
        if ! run_pip_with_retries "Installing from the bundle's signed lock" 1 \
            "$REACHABLE_BUILD_VENV/bin/python" -u -m pip install --no-deps --require-hashes \
                -r "$REACHABLE_AIRGAP_BUNDLE_ROOT/wheelhouse/requirements.lock"; then
            discard_incoming_runtime
            exit 1
        fi
        print_ok "Installed offline from the bundle (hash-pinned, manifest-bound)"
        publish_incoming_runtime
        configure_shell_path
        return
    fi
    if [[ "$CONSTRAINTS_MODE" == "hash" ]]; then
        if ! run_pip_with_retries "Installing hash-pinned dependencies" "$REACHABLE_PIP_ATTEMPTS" \
            "$REACHABLE_BUILD_VENV/bin/python" -u -m pip install --require-hashes -r constraints.txt; then
            discard_incoming_runtime
            exit 1
        fi
        print_ok "Dependency install verified from hash-pinned constraints"
        CONSTRAINTS_FLAG="--no-deps"
    fi

    # Install the main wheel.  --find-links lets pip resolve any remaining
    # dependencies from the vendor directory; --only-binary for each vendor
    # package prevents fallback to source builds when no compiler is present.
    VENDOR_FIND_LINKS_REMOTE=""
    if [[ "$HAS_VENDOR_REMOTE" == true ]]; then
        VENDOR_FIND_LINKS_REMOTE="--find-links vendor/"
    fi
    # Intentional word-splitting for optional pip flags.
    # shellcheck disable=SC2086,SC2046
    if ! run_pip_with_retries "Installing REACHABLE wheel" "$REACHABLE_PIP_ATTEMPTS" \
        "$REACHABLE_BUILD_VENV/bin/python" -u -m pip install \
        $VENDOR_FIND_LINKS_REMOTE \
        $(_vendor_only_binary_flags vendor/) \
        $CONSTRAINTS_FLAG "$WHEEL_FILE"; then
        if [[ "$HAS_VENDOR_REMOTE" == true ]]; then
            echo ""
            print_error "Vendor wheels were pre-installed but pip still failed."
            print_error "Report to: info@sthenosec.com"
        fi
        discard_incoming_runtime
        exit 1
    fi
    print_ok "Installation complete"
    publish_incoming_runtime

    # Write venv-initialized stamp — tells doctor not to re-resolve vendor packages.
    # Contains the list of vendor-installed packages so guarddog backfill skips them.
    if [[ "$HAS_VENDOR_REMOTE" == true ]]; then
        STAMP="$HOME/.reachable/venv/.vendor-stamp"
        : > "$STAMP"
        for whl in vendor/*.whl; do
            [[ -f "$whl" ]] || continue
            pkg=$(basename "$whl" | sed 's/-[0-9].*//' | tr '[:upper:]' '[:lower:]' | tr '_' '-')
            echo "$pkg" >> "$STAMP"
        done
        keep_vendor_wheels vendor
    fi

    # Restore the caller's working directory before deleting the temp tree.
    # This matters for curl | bash --vibe installs, where reach-vibe should
    # default to the repo the user launched the installer from, not the
    # transient download directory.
    if [[ -d "$INSTALLER_START_PWD" ]]; then
        cd "$INSTALLER_START_PWD"
    fi

    # Cleanup
    rm -rf "$DOWNLOAD_DIR"

    # If running in GitHub Actions, add venv + tools to PATH for subsequent steps
    if [[ -n "${GITHUB_PATH:-}" ]]; then
        # F-009c: idempotent — don't double-append on re-runs (CWE-426)
        grep -qxF "$HOME/.reachable/venv/bin" "$GITHUB_PATH" 2>/dev/null \
            || echo "$HOME/.reachable/venv/bin" >> "$GITHUB_PATH"
        grep -qxF "$HOME/.reachable/tools/bin" "$GITHUB_PATH" 2>/dev/null \
            || echo "$HOME/.reachable/tools/bin" >> "$GITHUB_PATH"
    fi

    configure_shell_path
}

# -----------------------------------------------------------------------------
# Verify Installation
# -----------------------------------------------------------------------------
# Enclave steps for --bundle, before doctor. Each is an existing reachctl verb
# (AIRGAP-INSTALLER D15); this only sequences them. Without them doctor would
# try to download scanners and a vulnerability DB the enclave cannot reach.
bundle_enclave_setup() {
    local reachctl_bin="$1"
    local root="${REACHABLE_AIRGAP_BUNDLE_ROOT%/}"
    print_step "Staging the bundle's scanners"
    local tool archive
    for tool in syft grype gitleaks actionlint; do
        archive="$(ls "$root"/tools/"${tool}"_*_linux_*.tar.gz 2>/dev/null | head -1 || true)"
        if [[ -z "$archive" ]]; then
            print_error "The bundle carries no $tool archive under tools/ -- rebuild it"
            exit 1
        fi
        "$reachctl_bin" doctor prestage "$tool" "$archive" || exit 1
    done
    print_step "Importing the licence"
    "$reachctl_bin" token import "$AIRGAP_MIRROR_ROOT" || exit 1
    # Asked with REACHABLE_OFFLINE removed: a scan in a new shell has no
    # exported variable, so air-gap must hold from the installed licence alone.
    if ! env -u REACHABLE_OFFLINE "$HOME/.reachable/venv/bin/python" -I -c \
        'import sys; from reachable.core.airgap import air_gap_enabled; sys.exit(0 if air_gap_enabled() else 1)'; then
        print_error "The imported licence does not turn air-gap on (plan is not airgap)."
        print_error "A scan in a new shell would be allowed to reach the internet. Import an airgap-plan licence."
        exit 1
    fi
    print_step "Importing the signed intel snapshot"
    "$reachctl_bin" airgap feed import --from "$AIRGAP_MIRROR_ROOT" || exit 1
    print_step "Installing the venv scanners from the bundle (offline)"
    "$reachctl_bin" doctor --yes || exit 1
}

# Keep the verified vendor wheels the venv was built from (reach-core design
# §16a rule 3, b286 #51): GuardDog setup reinstalls a stamped package that no
# longer imports from here. Replaced on every install; before b286 they were
# deleted with the temp tree, leaving nothing to repair from.
keep_vendor_wheels() {
    local source_dir="$1"
    local kept="$HOME/.reachable/vendor-wheels"
    rm -rf "$kept"
    mkdir -p "$kept"
    cp "$source_dir"/*.whl "$kept"/
}

# Run a command with a wall-clock limit, portably: macOS has no `timeout(1)`.
# The command runs in its own process group so the whole tree (doctor starts
# scanner downloads) is stopped at the limit; exit 124 and a message name the
# command and the limit. Output is inherited, not captured.
run_bounded() {
    local limit="$1"
    shift
    "$PY_BIN" -I -c '
import os, signal, subprocess, sys

limit = int(sys.argv[1])
cmd = sys.argv[2:]
proc = subprocess.Popen(cmd, start_new_session=True)


def stop():
    os.killpg(proc.pid, signal.SIGTERM)
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()


try:
    rc = proc.wait(timeout=limit)
except subprocess.TimeoutExpired:
    stop()
    shown = [os.path.basename(cmd[0])] + cmd[1:3]
    sys.stderr.write("timed out after %d s: %s\n" % (limit, " ".join(shown)))
    sys.exit(124)
except KeyboardInterrupt:
    stop()
    raise
sys.exit(rc if rc >= 0 else 128 - rc)
' "$limit" "$@"
}

verify_installation() {
    print_header "Verification"

    VENV_REACHCTL="$HOME/.reachable/venv/bin/reachctl"
    mkdir -p "$REACHABLE_TMP_ROOT"
    if bundle_mode_enabled; then
        bundle_enclave_setup "$VENV_REACHCTL"
    fi

    echo ""
    echo -e "${BOLD}Doctor:${NC}"
    print_info "Installing required scanners and downloading the latest vulnerability database."
    print_info "Estimated time: 1-5 minutes on a normal connection; timeout: 10 minutes."
    if [[ "$REACHABLE_INSTALLER_AGENT_SETUP" == "1" ]]; then
        local doctor_log
        doctor_log="$(mktemp "$REACHABLE_TMP_ROOT/doctor.XXXXXX")"
        print_info "Doctor started"
        if run_bounded "$REACHABLE_DOCTOR_MAX_TIME" "$VENV_REACHCTL" doctor --full > "$doctor_log" 2>&1; then
            if [[ -n "${INSTALL_LOG:-}" ]]; then
                {
                    echo ""
                    echo "=== doctor output ==="
                    cat "$doctor_log"
                } >> "$INSTALL_LOG"
            fi
            print_ok "Doctor passed"
        else
            if [[ -n "${INSTALL_LOG:-}" ]]; then
                {
                    echo ""
                    echo "=== doctor output ==="
                    cat "$doctor_log"
                } >> "$INSTALL_LOG"
            fi
            print_error "Verification failed: doctor did not complete successfully (see $INSTALL_LOG)"
            rm -f "$doctor_log"
            exit 1
        fi
        rm -f "$doctor_log"
    else
        if ! run_bounded "$REACHABLE_DOCTOR_MAX_TIME" "$VENV_REACHCTL" doctor --full 2>&1 | sed 's/^/  /'; then
            print_error "Verification failed: reachctl doctor --full did not complete successfully"
            exit 1
        fi
    fi

    echo ""
    echo -e "${BOLD}Self-test:${NC}"
    print_info "Selftest started"
    if [[ "${REACHABLE_INSTALLER_VERBOSE_SELFTEST:-0}" == "1" ]]; then
        if run_bounded "$REACHABLE_SELFTEST_MAX_TIME" "$VENV_REACHCTL" selftest 2>&1 | sed 's/^/  /'; then
            print_ok "Selftest passed"
        else
            print_error "Verification failed: reachctl selftest did not pass (output above)"
            exit 1
        fi
    else
        selftest_log="$(mktemp "$REACHABLE_TMP_ROOT/selftest.XXXXXX")"
        if run_bounded "$REACHABLE_SELFTEST_MAX_TIME" "$VENV_REACHCTL" selftest --quiet > "$selftest_log" 2>&1; then
            if [[ -n "${INSTALL_LOG:-}" ]]; then
                {
                    echo ""
                    echo "=== selftest output ==="
                    cat "$selftest_log"
                } >> "$INSTALL_LOG"
            fi
            print_ok "Selftest passed"
        else
            if [[ -n "${INSTALL_LOG:-}" ]]; then
                {
                    echo ""
                    echo "=== selftest output ==="
                    cat "$selftest_log"
                } >> "$INSTALL_LOG"
            fi
            # A runtime that fails its own selftest is not installed. Until
            # 2026-10-27 this warned "non-fatal" and the install reported
            # success over it.
            print_error "Verification failed: reachctl selftest did not pass:"
            tail -20 "$selftest_log" | sed 's/^/    /' >&2
            if [[ -n "${INSTALL_LOG:-}" ]]; then
                print_info "Full output: $INSTALL_LOG"
            fi
            rm -f "$selftest_log"
            exit 1
        fi
        rm -f "$selftest_log"
    fi

    echo ""
    echo -e "${BOLD}Version:${NC}"
    if [[ "$REACHABLE_INSTALLER_AGENT_SETUP" == "1" ]]; then
        local version_line
        version_line="$("$VENV_REACHCTL" --version 2>/dev/null | sed -n '1p' || "$VENV_REACHCTL" version 2>/dev/null | sed -n '1p' || true)"
        print_info "$version_line"
    else
        "$VENV_REACHCTL" version 2>&1 | sed 's/^/  /'
    fi
}

# A directory the daemon may be pointed at: anything except the user's home
# directory and a filesystem root. Git is not required (see run_vibe_setup).
vibe_workspace_is_wireable() {
    local candidate
    candidate="$(cd -- "$1" 2>/dev/null && pwd -P)" || return 1
    [[ -n "$candidate" ]] || return 1
    case "$candidate" in
        /|"$(cd -- "$HOME" && pwd -P)") return 1 ;;
    esac
    [[ "$candidate" != "$(cd -- "$candidate/.." && pwd -P)" ]] || return 1
    return 0
}

resolve_vibe_workspace() {
    if [[ -n "$VIBE_WORKSPACE" ]]; then
        echo "$VIBE_WORKSPACE"
        return
    fi
    if [[ -n "${INSTALLER_START_PWD:-}" ]] && [[ -d "$INSTALLER_START_PWD" ]]; then
        if command -v git &>/dev/null; then
            if git -C "$INSTALLER_START_PWD" rev-parse --show-toplevel &>/dev/null; then
                git -C "$INSTALLER_START_PWD" rev-parse --show-toplevel
                return
            fi
        fi
        echo "$INSTALLER_START_PWD"
        return
    fi
    if command -v git &>/dev/null; then
        if git -C "$PWD" rev-parse --show-toplevel &>/dev/null; then
            git -C "$PWD" rev-parse --show-toplevel
            return
        fi
    fi
    echo "$PWD"
}

# Always states the resolved surface and why it was resolved that way, so that
# "no daemon" is never something a user has to infer from its absence.
announce_vibe_surface() {
    if [[ "$ENABLE_VIBE_CODING" == true ]]; then
        print_step "Continuous surface: installing (reason: $VIBE_SURFACE_REASON)"
        print_info "Daemon, agent hooks, MCP server, and generated skills."
        if [[ "$VIBE_SURFACE_REASON" == "default" ]]; then
            print_info "Pass --no-vibe on CI runners and other ephemeral hosts to skip it."
        fi
    else
        print_step "Continuous surface: not installed (reason: $VIBE_SURFACE_REASON)"
        print_info "Scanner only: no daemon, no agent hooks, no MCP server, no skills."
        print_info "reachctl scan and reachctl remediate work; reachctl vibe * does not."
        print_info "To add the surface later, rerun the installer with --vibe."
        if [[ -n "$VIBE_WORKSPACE" ]]; then
            print_warn "--repo/--workspace '$VIBE_WORKSPACE' is unused: nothing is being wired."
        fi
    fi
}

run_vibe_setup() {
    announce_vibe_surface

    if [[ "$ENABLE_VIBE_CODING" != true ]]; then
        return
    fi

    local reachctl_bin="$HOME/.reachable/venv/bin/reachctl"
    local workspace
    workspace="$(resolve_vibe_workspace)"

    print_step "Configuring reach-vibe"
    print_info "Workspace: $workspace"

    if [[ ! -x "$reachctl_bin" ]]; then
        print_warn "reachctl binary not found after install; skipping reach-vibe setup"
        VIBE_SETUP_FAILED="reachctl binary not found after install"
        print_info "Retry with the installer from your repo root:"
        print_info "  curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --vibe --repo /path/to/repo"
        return
    fi

    if [[ ! -d "$workspace" ]]; then
        print_warn "Workspace not found: $workspace"
        VIBE_SETUP_FAILED="workspace not found: $workspace"
        print_info "Retry with the installer and an explicit repo path:"
        print_info "  curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --vibe --repo /path/to/repo"
        return
    fi

    # A workspace does not need to be a git repository. Until 2026-10-26 a
    # plain directory was skipped here with "does not look like a git
    # repository" and the user told to retry from a repo root; a tester had to
    # `git init` to get wired. The daemon, the scanner and the default
    # `inplace` remediation mode handle non-git workspaces (reach-core
    # `baseline_config.current_branch_state`); only remediation's branch and
    # worktree modes need git, and they refuse by themselves. What the git
    # check was really guarding against is wiring the whole home directory
    # or the filesystem root as one workspace, so that is the check now.
    if ! vibe_workspace_is_wireable "$workspace"; then
        print_warn "Refusing to wire $workspace as a workspace: it is your home directory or a filesystem root"
        VIBE_SETUP_FAILED="refused to wire $workspace (home directory or filesystem root)"
        print_info "Retry from the project directory, or name it:"
        print_info "  curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --vibe --repo /path/to/project"
        return
    fi

    # `wire-workspace`, not `install`. Nothing is installed at this point --
    # the wheel and the daemon are already on the machine. This configures one
    # workspace. The old name made three separate callers each believe they
    # had to run it (here, the plugin's setup.sh, and its repair.sh), so a
    # workspace got wired up to three times and a failure in the last one
    # read as a failed install.
    #
    # reach-core keeps `install` as a hidden forwarding alias precisely so
    # THIS file can change first. Once this installer has propagated, that
    # alias gets deleted -- see reach_agent/cli.py.
    # No `--ci` (decision D-4, 2026-10-27). In reach-core it made wire-workspace
    # install the Gate 1 guardrail skills without forcing them, so any host with
    # CI set got none; that coupling is gone (reach-core 5b8136c0). Its only
    # other effect is a `reachctl doctor --ci` tool preflight, which
    # verify_installation has already done (`doctor --full`). SINGLE-INSTALL-MODE:
    # install.sh adds no CI behaviour of its own.
    local -a vibe_cmd=("$reachctl_bin" vibe wire-workspace --repo "$workspace")
    local agent_name
    if ((${#VIBE_AGENTS[@]})); then
        for agent_name in "${VIBE_AGENTS[@]}"; do
            # wire-workspace expects the internal agent id (underscores, not hyphens)
            agent_name="${agent_name//-/_}"
            vibe_cmd+=(--agent "$agent_name")
        done
    fi
    local wire_limit="$REACHABLE_WIRE_MAX_TIME"
    if [[ "$VIBE_RUN_BASELINE" == true ]]; then
        vibe_cmd+=(--baseline-scan)
        wire_limit="$REACHABLE_WIRE_BASELINE_MAX_TIME"
    fi

    if [[ "$REACHABLE_INSTALLER_AGENT_SETUP" == "1" ]]; then
        local vibe_log
        vibe_log="$(mktemp "$REACHABLE_TMP_ROOT/vibe-install.XXXXXX")"
        print_info "Workspace wiring started"
        local vibe_rc=0
        run_bounded "$wire_limit" "${vibe_cmd[@]}" > "$vibe_log" 2>&1 || vibe_rc=$?
        if [[ -n "${INSTALL_LOG:-}" ]]; then
            {
                echo ""
                echo "=== reach-vibe setup output ==="
                cat "$vibe_log"
            } >> "$INSTALL_LOG"
        fi
        if [[ $vibe_rc -eq 0 ]]; then
            print_ok "Workspace wired"
            local ui_output
            ui_output="$("$reachctl_bin" vibe ui --repo "$workspace" --no-open 2>/dev/null || true)"
            VIBE_UI_URL="$(printf '%s\n' "$ui_output" | awk '/^https?:\/\// { url = $0 } END { print url }')"
            if [[ -n "$VIBE_UI_URL" ]]; then
                print_info "Reachable page: $(results_page_url "$VIBE_UI_URL")"
            fi
        elif [[ $vibe_rc -eq 3 ]]; then
            # wire-workspace's WIRE_WORKSPACE_HELD_EXIT: the agent-config guard
            # flagged an agent's auto-loaded config, so nothing was wired for it.
            print_error "The agent-config guard held this workspace; nothing was wired for the flagged agent:"
            grep -E '^[[:space:]]*held:' "$vibe_log" | while IFS= read -r held_line; do
                print_error "  ${held_line#"${held_line%%[![:space:]]*}"}"
            done
            VIBE_SETUP_FAILED="the agent-config guard held the agent (see the held: lines above and $INSTALL_LOG)"
        else
            print_warn "Reachable is installed, but connecting it to this folder failed (see $INSTALL_LOG)"
            VIBE_SETUP_FAILED="reachctl vibe wire-workspace exited $vibe_rc (see $INSTALL_LOG)"
            # Run from the agent's setup: the user retries in the agent, never
            # with a raw reachctl line (§16a rule 4).
            print_info "To try again, say \`reachable: setup\`."
        fi
        rm -f "$vibe_log"
    elif run_bounded "$wire_limit" "${vibe_cmd[@]}"; then
        print_ok "reach-vibe installed for $workspace"
        local ui_output
        ui_output="$("$reachctl_bin" vibe ui --repo "$workspace" --no-open 2>/dev/null || true)"
        VIBE_UI_URL="$(printf '%s\n' "$ui_output" | awk '/^https?:\/\// { url = $0 } END { print url }')"
        if [[ -n "$VIBE_UI_URL" ]]; then
            print_info "Reachable page: $(results_page_url "$VIBE_UI_URL")"
        fi
    else
        print_warn "reach-vibe setup failed, but REACHABLE itself is installed"
        VIBE_SETUP_FAILED="reachctl vibe wire-workspace exited non-zero (see $INSTALL_LOG)"
        print_info "Retry later with: ${vibe_cmd[*]}"
    fi
}

# The Reachable page at its Results tab (reach-core design §16a rule 4, b286
# #6/#22): `reachctl vibe ui` prints the page root with ?workspace=.
results_page_url() {
    local base="${1%%\?*}"
    local query="${1#"$base"}"
    printf '%s/results%s\n' "${base%/}" "$query"
}

# -----------------------------------------------------------------------------
# Print Success Message
# -----------------------------------------------------------------------------
print_success() {
    local check_updates_cmd="curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --list"
    local upgrade_cmd="curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --update"
    local doctor_hint="reachctl doctor          # Add AI and GitHub tokens"
    local path_hint=""
    local summary_mode="${REACHABLE_INSTALLER_SUMMARY:-auto}"
    local compact_success=false
    local surface_line
    # State the surface explicitly in the upgrade command so an upgrade
    # reproduces this install instead of re-deciding it.
    if [[ "$ENABLE_VIBE_CODING" == true ]]; then
        upgrade_cmd="curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --update --vibe"
        surface_line="Surface: continuous — daemon, agent hooks, MCP server, skills (reason: $VIBE_SURFACE_REASON)"
    else
        upgrade_cmd="curl -fsSL ${PUBLIC_INSTALL_URL} | bash -s -- --update --no-vibe"
        surface_line="Surface: scanner only — no daemon, hooks, MCP server, or skills (reason: $VIBE_SURFACE_REASON)"
    fi
    case "$PATH_CONFIG_STATUS" in
        updated)
            path_hint="PATH configured in $PATH_CONFIG_TARGET — open a new shell to pick it up."
            ;;
        already-configured)
            path_hint="PATH already configured in $PATH_CONFIG_TARGET."
            ;;
        *)
            # Display text for the user, not a path this script expands.
            # shellcheck disable=SC2088
            path_hint="~/.reachable/venv/bin is available to the installer runtime."
            ;;
    esac
    if [[ "$summary_mode" == "compact" ]]; then
        compact_success=true
    elif [[ "$summary_mode" == "auto" ]]; then
        # No CI check here: this script detects no CI (see ENABLE_VIBE_CODING
        # above; SINGLE-INSTALL-MODE). A pipeline that wants the short form
        # sets REACHABLE_INSTALLER_SUMMARY=compact.
        if [[ "$ENABLE_VIBE_CODING" == true ]] && ((${#VIBE_AGENTS[@]} > 0)); then
            compact_success=true
        fi
    fi

    echo ""
    echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    if [[ "$compact_success" == true ]]; then
        if [[ "$UPDATE_MODE" == true ]]; then
            echo -e "${GREEN}  ✓ reachable upgraded successfully${NC}"
        elif [[ "$CLEAN_DATA" == true ]]; then
            echo -e "${GREEN}  ✓ reachable installed successfully (clean install)${NC}"
        else
            echo -e "${GREEN}  ✓ reachable installed successfully${NC}"
        fi
    elif [[ "$UPDATE_MODE" == true ]]; then
        echo -e "${GREEN}  ✓ REACHABLE upgraded successfully!${NC}"
    elif [[ "$CLEAN_DATA" == true ]]; then
        echo -e "${GREEN}  ✓ REACHABLE installed successfully! (clean install)${NC}"
    else
        echo -e "${GREEN}  ✓ REACHABLE installed successfully!${NC}"
    fi
    echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
    if [[ "$compact_success" == true ]]; then
        if [[ -n "$VIBE_UI_URL" ]]; then
            echo "  Reachable page: $(results_page_url "$VIBE_UI_URL")"
        fi
        echo "  $surface_line"
        echo "  $path_hint"
        if [[ -n "${INSTALL_LOG:-}" ]]; then
            echo "  Install log: $INSTALL_LOG"
        fi
        if [[ "$ENABLE_VIBE_CODING" == true ]]; then
            echo "  Next: say \`reachable: settings\`"
        else
            echo "  Next: run reachctl doctor, then reachctl scan /path/to/repo."
        fi
        echo ""
        return
    fi
    echo -e "  ${BOLD}Installed:${NC}"
    echo "    $surface_line"
    echo ""
    echo -e "  ${BOLD}Start Here:${NC}"
    if [[ "$ENABLE_VIBE_CODING" == true ]]; then
        if [[ -n "$VIBE_UI_URL" ]]; then
            echo "    Reachable page: $(results_page_url "$VIBE_UI_URL")"
        fi
        echo "    reachctl vibe ui         # Open the Reachable page"
        echo "    reachctl vibe status     # Show daemon and latest scan state"
    else
        echo "    reachctl scan /path      # Scan a repository"
    fi
    echo "    reachctl primer          # Full quick-start guide"
    echo "    $path_hint"
    echo ""
    echo -e "  ${BOLD}Enable AI:${NC}"
    echo "    Strongly recommended for better verdict quality and performance."
    echo "    $doctor_hint"
    echo "    OpenRouter: https://openrouter.ai/settings/keys"
    echo "    OpenAI:     https://platform.openai.com/api-keys"
    echo "    Anthropic:  https://console.anthropic.com/settings/keys"
    echo ""
    if [[ -n "$BACKUP_DIR" ]]; then
        echo -e "  ${BOLD}Backup:${NC} $BACKUP_DIR"
        echo ""
    fi
    echo -e "  ${BOLD}Maintain:${NC}"
    echo "    Installed:     v${VERSION}"
    echo "    List releases: $check_updates_cmd"
    echo "    Upgrade:       $upgrade_cmd"
    echo ""
    echo "  Docs: https://sthenosec.com  |  Support: info@sthenosec.com"
    echo "  © 2026 Sthenos Security, Inc. All rights reserved."
    echo ""
}

# B7 C3 path 4, no working runtime. The removal is reach-core's
# `uninstall_core.py --full` (the same bytes every plugin ships in scripts/, U9),
# fetched with `uninstall-layout.json` from the release this script resolved and
# checked by SHA-384 against the signed release manifest, as the wheel is (Q3).
# This script removes nothing itself: what the records name, the U3 order and the
# delete guard (only Reachable's default folders, or a folder proven by its own
# state.db/install.db tables) are uninstall_core's. It exits with its code.
# The P-384 half authenticates the manifest here (the openssl bootstrap): the
# ML-DSA half needs the verifier's venv, which a no-runtime host does not have.
UNINSTALLER_FILES=(uninstall_core.py uninstall-layout.json)
run_uninstall_without_runtime() {
    local -a export_args=()
    [[ $# -eq 0 ]] || export_args=("$@")
    if [[ ! -e "$HOME/.reachable" && ! -e "$HOME/.reachable-cache" ]]; then
        print_info "Nothing to uninstall."
        exit 0
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        print_error "Reachable's program is gone and python3 isn't installed, so nothing could be removed. Install python3 and run this again."
        exit 1
    fi
    if [[ "$ASSUME_YES" != true ]] && ! installer_has_tty; then
        print_error "No terminal to confirm on. Run again with --yes and --export PATH or --no-export. Nothing was removed."
        exit 2
    fi
    PY_BIN="$(command -v python3)"
    print_info "Reachable's program is not working here; removing what its records name."
    apply_version_selection
    local work
    work="$(mktemp -d)"
    # shellcheck disable=SC2064
    trap "rm -rf '$work'" EXIT
    local f
    for f in key-list.json reachable-signed-manifest.json reachable-signed-manifest.json.p384.sig \
             verify_release_manifest.py constraints.txt "${UNINSTALLER_FILES[@]}"; do
        if ! (cd "$work" && download_dist_artifact "Downloading $f" "$f" "$f") >/dev/null; then
            print_error "Could not fetch $f from the release. Nothing was removed."
            exit 1
        fi
    done
    local sig_name
    while IFS= read -r sig_name; do
        [[ -n "$sig_name" ]] || continue
        if ! (cd "$work" && download_dist_artifact "Downloading $sig_name" "$sig_name" "$sig_name") >/dev/null; then
            print_error "Could not fetch $sig_name from the release. Nothing was removed."
            exit 1
        fi
    done < <("$PY_BIN" -I -c '
import json, sys
doc = json.load(open(sys.argv[1]))
print("\n".join("key-list." + k["key_id"] + ".sig" for k in doc["keys"] if k["role"] == "root-ecdsa-p384"))
' "$work/key-list.json")
    if ! (cd "$work" && _bootstrap_openssl_verify) \
        || ! "$PY_BIN" -I - "$work" "${UNINSTALLER_FILES[@]}" <<'UNINSTALLER_DIGESTS'
import hashlib, json, pathlib, sys
d = pathlib.Path(sys.argv[1])
digests = {a["name"]: a["sha384"] for a in json.loads((d / "reachable-signed-manifest.json").read_text())["artifacts"]}
for name in sys.argv[2:]:
    if digests.get(name) != hashlib.sha384((d / name).read_bytes()).hexdigest():
        sys.exit(f"{name}: not bound by the release manifest, or its SHA-384 differs")
UNINSTALLER_DIGESTS
    then
        print_error "The uninstaller files did not match the release. Nothing was removed."
        exit 1
    fi
    local code=0
    if [[ "$ASSUME_YES" == true ]]; then
        "$PY_BIN" -I "$work/uninstall_core.py" --full --yes ${export_args[@]+"${export_args[@]}"} || code=$?
    else
        "$PY_BIN" -I "$work/uninstall_core.py" --full --preview || code=$?
        if [[ "$code" -eq 0 ]]; then
            if installer_ask_yes_no "Remove Reachable from this computer?"; then
                [[ ${#export_args[@]} -gt 0 ]] || export_args=(--no-export)
                "$PY_BIN" -I "$work/uninstall_core.py" --full --yes ${export_args[@]+"${export_args[@]}"} < /dev/tty || code=$?
            else
                print_info "Nothing was removed."
            fi
        fi
    fi
    exit "$code"
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------
# `--uninstall`: the same removal as `reachable: uninstall --full`, for the
# user who installed with curl and wants out the same way. Everything runs
# through the installed reachctl (reach-core `reach_agent/cli.py uninstall
# --full`, AGENT-INTEGRATION-UNIFIED-INSTALL-DESIGN.md "Two Uninstalls"); this
# script only asks the question and names what is left when it cannot run.
run_uninstall() {
    local reachctl="$HOME/.reachable/venv/bin/reachctl"
    local workspace
    local -a export_args=()
    workspace="$(resolve_vibe_workspace)"
    print_header "REACHABLE Uninstall"
    if [[ -n "$UNINSTALL_EXPORT_PATH" && "$UNINSTALL_NO_EXPORT" == true ]]; then
        print_error "Choose --export PATH or --no-export, not both."
        exit 2
    fi
    recover_interrupted_upgrade
    if [[ -n "$UNINSTALL_EXPORT_PATH" ]]; then
        export_args=(--export "$UNINSTALL_EXPORT_PATH")
    elif [[ "$UNINSTALL_NO_EXPORT" == true ]]; then
        export_args=(--no-export)
    fi
    if [[ "$ASSUME_YES" == true && ${#export_args[@]} -eq 0 ]]; then
        print_error "Choose --export PATH or --no-export before using --yes. Nothing was removed."
        exit 2
    fi
    if [[ ! -x "$reachctl" ]]; then
        run_uninstall_without_runtime ${export_args[@]+"${export_args[@]}"}
        return
    fi
    if [[ "$ASSUME_YES" == true ]]; then
        "$reachctl" vibe uninstall --full --yes --workspace "$workspace" "${export_args[@]}"
    else
        # curl | bash has a pipe on stdin. Give the installed CLI the terminal
        # so it can preview, offer an export and confirm in that order.
        "$reachctl" vibe uninstall --full --workspace "$workspace" "${export_args[@]}" < /dev/tty
    fi
}

main() {
    if [[ "$REACHABLE_INSTALLER_AGENT_SETUP" == "1" && "$UPDATE_MODE" == true ]]; then
        print_header "reachable upgrade v${VERSION}"
    elif [[ "$REACHABLE_INSTALLER_AGENT_SETUP" == "1" && "$CLEAN_DATA" == true ]]; then
        print_header "reachable clean install v${VERSION}"
    elif [[ "$REACHABLE_INSTALLER_AGENT_SETUP" == "1" ]]; then
        print_header "reachable installer v${VERSION}"
    elif [[ -n "$LOCAL_WHEEL" ]]; then
        print_header "REACHABLE Local Install"
    elif [[ "$UPDATE_MODE" == true ]]; then
        print_header "REACHABLE Upgrade v${VERSION}"
    elif [[ "$CLEAN_DATA" == true ]]; then
        print_header "REACHABLE Clean Install v${VERSION}"
    else
        print_header "REACHABLE Installer v${VERSION}"
    fi
    
    detect_environment
    handle_existing_install
    download_and_install
    if [[ "$INSTALL_ONLY" == true ]]; then
        print_ok "Bundle install-only complete: signed bundle verified and hash-locked wheels installed offline."
        print_info "Enclave setup, doctor, selftest, surface wiring and scans were not run."
        commit_runtime
        return
    fi
    verify_installation
    # Doctor has finished writing into the venv. The row is the install's last write into the tree (L1/L7),
    # then commit_runtime drops venv.previous and clears the rollback trap, before the daemon starts.
    record_install_manifest "$HOME/.reachable/venv"
    commit_runtime
    run_vibe_setup
    if [[ -n "$VIBE_SETUP_FAILED" ]]; then
        print_error "REACHABLE is installed but this workspace was NOT wired: $VIBE_SETUP_FAILED"
        print_info "Fix the cause above and run: reachable: setup   (or rerun this installer with --repo /path/to/project)"
        exit 1
    fi
    print_success
}

if [[ "${REACHABLE_INSTALLER_SOURCE_ONLY:-}" != "1" ]]; then
    # Before the install log or anything else is written (TP-D3).
    refuse_root_unless_allowed
    if [[ "$UNINSTALL_MODE" == true ]]; then
        # No install log: it would be written into the directory being removed.
        run_uninstall
        exit 0
    fi
    setup_install_log

    if [[ "${REACHABLE_INSTALLER_VERIFY_ONLY:-}" == "1" ]]; then
        # verify_installation bounds doctor with run_bounded, which drives the timer from $PY_BIN; main resolves it,
        # this mode skips main, so it resolves it here (it was unset and every verify-only run died on it).
        if ! PY_BIN="$(resolve_python_bin)"; then
            print_error "Python 3.11+ not found"
            exit 1
        fi
        verify_installation
    else
        main "$@"
    fi
fi
