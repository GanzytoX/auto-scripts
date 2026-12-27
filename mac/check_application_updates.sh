#!/bin/zsh

# Read-only update check: reports which applications and packages have updates available.
# It never installs, upgrades or removes anything; updates are applied manually.

SCRIPT_DIR="${0:A:h}"
SCRIPT_NAME="${0:t}"
source "$SCRIPT_DIR/lib/common.zsh" || exit 1

REFRESH=1
GREEDY=1
SHOW_UNTRACKED=0

usage() {
    print -r -- "Usage: $SCRIPT_NAME [--no-refresh] [--no-greedy] [--show-untracked]"
    print -r -- "  --no-refresh      Do not refresh Homebrew metadata first (faster, may be stale)."
    print -r -- "  --no-greedy       Skip casks that update themselves (auto_updates / latest)."
    print -r -- "  --show-untracked  List apps whose updates could not be checked, with the reason."
    print -r -- "This script is read-only: it never installs or changes anything."
    print -r -- "Exit status: 0 nothing pending, 1 error, 2 usage, $EXIT_UPDATE_AVAILABLE updates available."
}

while (( $# > 0 )); do
    case "$1" in
        --no-refresh) REFRESH=0 ;;
        --no-greedy) GREEDY=0 ;;
        --show-untracked) SHOW_UNTRACKED=1 ;;
        -h|--help) usage; exit 0 ;;
        *) print_error "Unknown option: $1"; usage >&2; exit 2 ;;
    esac
    shift
done

TOTAL=0
HAD_ERROR=0
typeset -a SUMMARY=()

TMP_DIR="$(mktemp -d -t check-app-updates)" || { print_error "Could not create a temporary directory."; exit 1; }
trap 'rm -rf "$TMP_DIR"' EXIT

# Placeholder-safe table output (tab-separated input never has empty fields).
table_header() {
    printf '  %-38s %-18s %-18s %s\n' "$1" "$2" "$3" "$4"
    printf '  %-38s %-18s %-18s %s\n' "--------------------------------------" "------------------" "------------------" "----------------"
}

# record_section <label> <count>
record_section() {
    SUMMARY+=("$(printf '%-34s %s' "$1" "$2")")
    (( TOTAL += $2 ))
}

# Apps outside Homebrew/App Store: checks the app's own Sparkle feed, then the Homebrew cask catalog.
# Output: tab-separated "KIND name installed latest source", "-" for empty fields.
IFS= read -r -d '' PY_APPS <<'PY'
import concurrent.futures as cf
import glob
import json
import os
import plistlib
import re
import sys
import urllib.request
import xml.etree.ElementTree as ET

catalog_path, tokens_path, macos = sys.argv[1:4]
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"


def vtuple(value):
    return tuple(int(x) for x in re.findall(r"\d+", value or ""))


def newer(latest, installed):
    """True/False, or None when either version has no numeric part."""
    a, b = vtuple(latest), vtuple(installed)
    if not a or not b:
        return None
    size = max(len(a), len(b))
    a = a + (0,) * (size - len(a))
    b = b + (0,) * (size - len(b))
    return a > b


tokens = set(open(tokens_path).read().split())
by_app = {}
managed = set()
if catalog_path != "-":
    for cask in json.load(open(catalog_path)):
        for artifact in cask.get("artifacts") or []:
            if not isinstance(artifact, dict):
                continue
            for app in artifact.get("app") or []:
                if not isinstance(app, str):
                    continue
                app = os.path.basename(app)
                if cask["token"] in tokens:
                    managed.add(app)
                current = by_app.get(app)
                if current is None or ("@" in current["token"] and "@" not in cask["token"]):
                    by_app[app] = cask


def sparkle_latest(url):
    request = urllib.request.Request(url, headers={"User-Agent": "check-application-updates"})
    with urllib.request.urlopen(request, timeout=15) as response:
        root = ET.fromstring(response.read())
    best = None
    best_key = ()
    for item in root.iter("item"):
        if item.find("{%s}channel" % SPARKLE) is not None:
            continue
        minimum = item.find("{%s}minimumSystemVersion" % SPARKLE)
        if minimum is not None and minimum.text and newer(minimum.text, macos):
            continue
        enclosure = item.find("enclosure")

        def field(name):
            element = item.find("{%s}%s" % (SPARKLE, name))
            if element is not None and element.text:
                return element.text.strip()
            if enclosure is not None:
                return enclosure.get("{%s}%s" % (SPARKLE, name))
            return None

        short, build = field("shortVersionString"), field("version")
        key = vtuple(short) or vtuple(build)
        if (short or build) and key >= best_key:
            best, best_key = (short, build), key
    return best


def check(path):
    name = os.path.basename(path)
    try:
        with open(os.path.join(path, "Contents", "Info.plist"), "rb") as handle:
            info = plistlib.load(handle)
    except Exception:
        return None
    if info.get("CFBundleIdentifier", "").startswith("com.apple."):
        return None
    if os.path.isdir(os.path.join(path, "Contents", "_MASReceipt")) or name in managed:
        return None

    display = name[:-4]
    short = str(info.get("CFBundleShortVersionString") or "")
    build = str(info.get("CFBundleVersion") or "")
    installed = short or build or "-"
    reason = "no update feed and no Homebrew cask"

    feed = info.get("SUFeedURL")
    if isinstance(feed, str) and feed.startswith(("http://", "https://")):
        try:
            latest = sparkle_latest(feed)
            if latest:
                l_short, l_build = latest
                result = newer(l_short, short) if l_short and short else None
                if result is None and l_build and build:
                    result = newer(l_build, build)
                if result is True:
                    return ("UPDATE", display, installed, l_short or l_build, "Sparkle")
                if result is False:
                    return None
            reason = "feed version not comparable"
        except Exception as error:
            reason = "feed unreachable (%s)" % type(error).__name__

    cask = by_app.get(name)
    if cask:
        # Drop the ",build" suffix and "-hash" suffixes (e.g. 4.0.1-53be01da) before comparing.
        version = re.split(r"[,+]|-[0-9a-f]{7,}$", str(cask.get("version") or ""))[0]
        if version in ("", "latest"):
            return ("UNTRACKED", display, installed, "-", "cask version is 'latest'")
        result = newer(version, short)
        if result is None:
            result = newer(version, build)
        old, new = vtuple(short), vtuple(version)
        if result is True and old and new[:len(old)] == old and len(new) - len(old) >= 2:
            # e.g. Android Studio reports 2026.2 while the cask says 2026.2.3.7: not a real signal.
            return ("UNTRACKED", display, installed, "-", "app reports a shorter version than the cask (%s)" % version)
        if result is True:
            source = "cask " + cask["token"] + (" (self-updating)" if cask.get("auto_updates") else "")
            return ("UPDATE", display, installed, version, source)
        if result is False:
            return None
        reason = "cask version not comparable"
    return ("UNTRACKED", display, installed, "-", reason)


paths = sorted(
    p for d in ("/Applications", os.path.expanduser("~/Applications"))
    for p in glob.glob(os.path.join(d, "*.app"))
)
with cf.ThreadPoolExecutor(max_workers=8) as pool:
    rows = [r for r in pool.map(check, paths) if r]
for row in sorted(rows, key=lambda r: (r[0] != "UPDATE", r[1].lower())):
    print("\t".join(row))
PY

# Global npm/pnpm outdated JSON -> "name current latest" (tab-separated), skipping self-managed packages.
IFS= read -r -d '' PY_NODE <<'PY'
import json
import sys

data = json.load(sys.stdin)
if isinstance(data, list):
    data = {(m.get("packageName") or m.get("name")): m for m in data}
for name, meta in sorted(data.items()):
    if name in ("npm", "pnpm", "corepack") or not isinstance(meta, dict):
        continue
    current, latest = meta.get("current"), meta.get("latest")
    if current and latest and current != latest:
        print(name, current, latest, sep="\t")
PY

clear_screen
print_info "=== macOS Application Updates (read-only) ==="
print

# --- 1. Homebrew -------------------------------------------------------------------------------
print_info "--- Homebrew formulae and casks ---"
typeset -a GREEDY_FLAG=()
(( GREEDY )) && GREEDY_FLAG=(--greedy)
BREW_OK=0
if ! command_exists brew; then
    print_warning "Homebrew is not installed or is not available in PATH."
    record_section "Homebrew" 0
else
    if (( REFRESH )); then
        brew update-if-needed >/dev/null 2>&1 || print_warning "Homebrew metadata could not be refreshed; results may be outdated."
    else
        print_info "Metadata not refreshed (--no-refresh); results may be stale."
    fi
    PINNED="$(brew list --pinned 2>/dev/null)"
    [[ -n "$PINNED" ]] && print_warning "Pinned (never upgraded): ${PINNED//$'\n'/, }"
    if BREW_OUT="$(brew outdated --verbose "${GREEDY_FLAG[@]}" 2>"$TMP_DIR/brew.err")"; then
        BREW_OK=1
        if [[ -z "$BREW_OUT" ]]; then
            print_success "Everything managed by Homebrew is up to date."
            record_section "Homebrew" 0
        else
            print -r -- "$BREW_OUT" | sed 's/^/  /'
            BREW_COUNT="$(print -r -- "$BREW_OUT" | grep -c .)"
            print_warning "$BREW_COUNT Homebrew package(s) can be updated."
            record_section "Homebrew" "$BREW_COUNT"
        fi
    else
        print_error "Homebrew could not determine outdated packages: $(tr '\n' ' ' < "$TMP_DIR/brew.err")"
        HAD_ERROR=1
        record_section "Homebrew (check failed)" 0
    fi
fi

# --- 2. Apps outside Homebrew ------------------------------------------------------------------
print
print_info "--- Applications installed outside Homebrew and the App Store ---"
if ! command_exists python3 || ! python3 -I -c '' >/dev/null 2>&1; then
    print_warning "python3 is required to read application metadata; section skipped."
    HAD_ERROR=1
    record_section "Other apps (check failed)" 0
else
    CATALOG="-"
    TOKENS_FILE="$TMP_DIR/tokens.txt"
    : > "$TOKENS_FILE"
    command_exists brew && brew list --cask > "$TOKENS_FILE" 2>/dev/null
    if command_exists curl; then
        print_info "Downloading the Homebrew cask catalog..."
        if fetch_url "https://formulae.brew.sh/api/cask.json" > "$TMP_DIR/cask.json" 2>"$TMP_DIR/cask.err"; then
            CATALOG="$TMP_DIR/cask.json"
        else
            print_warning "Cask catalog unavailable ($(tr '\n' ' ' < "$TMP_DIR/cask.err")); only apps with their own update feed are checked."
        fi
    else
        print_warning "curl is missing; only apps with their own update feed can be checked."
    fi

    print_info "Checking application update feeds..."
    if APPS_TSV="$(python3 -I -c "$PY_APPS" "$CATALOG" "$TOKENS_FILE" "$(sw_vers -productVersion)" 2>"$TMP_DIR/apps.err")"; then
        APP_UPDATES=0
        UNTRACKED_COUNT=0
        typeset -a UNTRACKED_LINES=()
        while IFS=$'\t' read -r kind app_name app_installed app_latest app_source; do
            [[ -z "$kind" ]] && continue
            if [[ "$kind" == UPDATE ]]; then
                (( APP_UPDATES == 0 )) && table_header "Application" "Installed" "Latest" "Source"
                printf '  %-38s %-18s %-18s %s\n' "$app_name" "$app_installed" "$app_latest" "$app_source"
                (( APP_UPDATES++ ))
            else
                (( UNTRACKED_COUNT++ ))
                UNTRACKED_LINES+=("$(printf '  %-38s %-18s %s' "$app_name" "$app_installed" "$app_source")")
            fi
        done <<< "$APPS_TSV"

        if (( APP_UPDATES > 0 )); then
            print_warning "$APP_UPDATES application(s) can be updated."
            print -r -- "  Cask-based results compare against the Homebrew catalog version and may differ from the app's own latest."
        else
            print_success "No updates found among the apps that could be checked."
        fi
        record_section "Other applications" "$APP_UPDATES"

        if (( UNTRACKED_COUNT > 0 )); then
            if (( SHOW_UNTRACKED )); then
                print
                print_info "Apps whose updates could not be checked:"
                print -rl -- "${UNTRACKED_LINES[@]}"
            else
                print -r -- "  $UNTRACKED_COUNT app(s) could not be checked (no feed or catalog match). Use --show-untracked to list them."
            fi
        fi
    else
        print_error "Could not check applications: $(tr '\n' ' ' < "$TMP_DIR/apps.err")"
        HAD_ERROR=1
        record_section "Other apps (check failed)" 0
    fi
fi

# --- 3. Mac App Store --------------------------------------------------------------------------
print
print_info "--- Mac App Store ---"
if command_exists mas; then
    if MAS_OUT="$(mas outdated 2>"$TMP_DIR/mas.err")"; then
        if [[ -z "$MAS_OUT" ]]; then
            print_success "No Mac App Store updates were found."
            record_section "Mac App Store" 0
        else
            print -r -- "$MAS_OUT" | sed 's/^/  /'
            MAS_COUNT="$(print -r -- "$MAS_OUT" | grep -c .)"
            print_warning "$MAS_COUNT Mac App Store update(s) are available."
            record_section "Mac App Store" "$MAS_COUNT"
        fi
    else
        print_error "mas could not check updates: $(tr '\n' ' ' < "$TMP_DIR/mas.err")"
        HAD_ERROR=1
        record_section "Mac App Store (check failed)" 0
    fi
else
    print_warning "'mas' is not installed, so App Store apps cannot be checked (brew install mas)."
    record_section "Mac App Store (mas missing)" 0
fi

# --- 4. macOS ----------------------------------------------------------------------------------
print
print_info "--- macOS system updates ---"
print_info "Querying Apple (this can take a few seconds)..."
SU_OUT="$(softwareupdate --list 2>&1)"
SU_RC=$?
if print -r -- "$SU_OUT" | grep -q "No new software available"; then
    print_success "No macOS updates were found."
    record_section "macOS" 0
elif (( SU_RC == 0 )) && print -r -- "$SU_OUT" | grep -q '^\* '; then
    print -r -- "$SU_OUT" | grep -E '^\s*(\*|Title:)' | sed -E 's/^[[:space:]]*/  /'
    SU_COUNT="$(print -r -- "$SU_OUT" | grep -c '^\* ')"
    print_warning "$SU_COUNT macOS update(s) are available."
    record_section "macOS" "$SU_COUNT"
else
    print_error "softwareupdate could not report updates (exit $SU_RC): $(print -r -- "$SU_OUT" | tail -3 | tr '\n' ' ')"
    HAD_ERROR=1
    record_section "macOS (check failed)" 0
fi

# --- 5. Global npm / pnpm ----------------------------------------------------------------------
for manager in npm pnpm; do
    print
    print_info "--- Global $manager packages ---"
    if ! command_exists "$manager"; then
        print_warning "$manager is not installed or is not available in PATH."
        record_section "Global $manager (missing)" 0
        continue
    fi

    # Both managers exit non-zero when updates exist, so the exit status is not an error signal.
    if [[ "$manager" == npm ]]; then
        npm outdated --global --json > "$TMP_DIR/$manager.json" 2>"$TMP_DIR/$manager.err"
    else
        pnpm outdated --global --format json > "$TMP_DIR/$manager.json" 2>"$TMP_DIR/$manager.err"
    fi
    if [[ ! -s "$TMP_DIR/$manager.json" ]]; then
        if [[ -s "$TMP_DIR/$manager.err" ]]; then
            print_error "$manager could not check global updates: $(tr '\n' ' ' < "$TMP_DIR/$manager.err")"
            HAD_ERROR=1
            record_section "Global $manager (check failed)" 0
        else
            print_success "No global $manager updates were found."
            record_section "Global $manager" 0
        fi
        continue
    fi

    if ! NODE_TSV="$(python3 -I -c "$PY_NODE" < "$TMP_DIR/$manager.json" 2>"$TMP_DIR/node.err")"; then
        print_error "$manager returned unreadable update data: $(tr '\n' ' ' < "$TMP_DIR/node.err")"
        HAD_ERROR=1
        record_section "Global $manager (check failed)" 0
        continue
    fi
    if [[ -z "$NODE_TSV" ]]; then
        print_success "No global $manager updates were found."
        record_section "Global $manager" 0
        continue
    fi

    table_header "Package" "Installed" "Latest" ""
    NODE_COUNT=0
    while IFS=$'\t' read -r pkg_name pkg_current pkg_latest; do
        printf '  %-38s %-18s %-18s\n' "$pkg_name" "$pkg_current" "$pkg_latest"
        (( NODE_COUNT++ ))
    done <<< "$NODE_TSV"
    print_warning "$NODE_COUNT global $manager package(s) can be updated."
    record_section "Global $manager" "$NODE_COUNT"
done
print -r -- "  npm and pnpm themselves are checked with manage_npm.sh and manage_pnpm.sh."

# --- Summary -----------------------------------------------------------------------------------
print
print_info "=== Summary: updates available ==="
print -rl -- "${SUMMARY[@]/#/  }"
print
if (( TOTAL > 0 )); then
    print_warning "$TOTAL update(s) available. Nothing was changed; update them manually."
    exit $EXIT_UPDATE_AVAILABLE
fi
if (( HAD_ERROR )); then
    print_error "Some checks failed (see above); this is not a confirmation that everything is up to date."
    exit 1
fi
print_success "Everything checked is up to date. Nothing was changed."
exit 0
