#!/bin/zsh

SCRIPT_DIR="${0:A:h}"
SCRIPT_NAME="${0:t}"
source "$SCRIPT_DIR/lib/common.zsh" || exit 1

# Output inventory warnings/notices to stdout so report redirections remain complete
print_warning() {
    print -r -- "${YELLOW}$*${NC}"
}

# Every failed operation is logged verbatim (command + real error) and printed in a final summary.
typeset -a FAIL_LOG=()
# log_failure <action> <path> <error output>
log_failure() {
    local err="${3//$'\n'/ | }"
    [[ -z "$err" ]] && err="(no error output; exit status unknown)"
    FAIL_LOG+=("$1: $2 -> $err")
    print -r -- "${RED}  FAILED: $1: $2${NC}"
    print -r -- "${RED}    reason: $err${NC}"
}

CLEAN_MODE=0
DRY_RUN_MODE=1
AUTO_YES=0

usage() {
    print -r -- "Usage: $SCRIPT_NAME [--clean|--delete] [-n|--dry-run] [-y|--yes]"
    print -r -- ""
    print -r -- "Options:"
    print -r -- "  --clean, --delete  Enable cleanup mode to remove detected residual files, old app versions,"
    print -r -- "              broken symlinks, Homebrew leftovers and receipts."
    print -r -- "  -n, --dry-run   Audit and report orphaned files without deleting anything (default)."
    print -r -- "  -y, --yes   Auto-confirm cleanup prompts (non-interactive mode)."
    print -r -- "  -h, --help  Show this help message."
}

while (( $# > 0 )); do
    case "$1" in
        --clean|--delete)
            CLEAN_MODE=1
            DRY_RUN_MODE=0
        ;;
        -n|--dry-run)
            DRY_RUN_MODE=1
            CLEAN_MODE=0
        ;;
        -y|--yes)
            AUTO_YES=1
        ;;
        -h|--help)
            usage
            exit 0
        ;;
        *)
            print_error "Unknown option: $1"
            usage >&2
            exit 2
        ;;
    esac
    shift
done

format_bytes() {
    local bytes="$1"
    if (( bytes < 1024 )); then
        printf "%d B" "$bytes"
    elif (( bytes < 1048576 )); then
        printf "%.1f KB" "$(( bytes / 1024.0 ))"
    elif (( bytes < 1073741824 )); then
        printf "%.2f MB" "$(( bytes / 1048576.0 ))"
    else
        printf "%.2f GB" "$(( bytes / 1073741824.0 ))"
    fi
}

HOME_REAL="${HOME:A}"
DOWNLOADS_REAL="$HOME_REAL/Downloads"

# True when the path is the Downloads folder, inside it, or a parent that contains it.
is_protected_path() {
    local p="${1:A}"
    [[ "$p" == "$DOWNLOADS_REAL" || "$p" == "$DOWNLOADS_REAL"/* || "$DOWNLOADS_REAL" == "$p"/* ]]
}

# remove_path <path> <use_sudo 0|1>
remove_path() {
    local p="$1" use_sudo="${2:-0}"
    [[ -z "$p" || "$p" == "/" ]] && return 1
    [[ ! -e "$p" && ! -L "$p" ]] && return 1
    if is_protected_path "$p"; then
        print_warning "Skipped protected path: $p"
        return 1
    fi
    local err
    if (( use_sudo )) && (( EUID != 0 )); then
        err="$(sudo rm -rf -- "$p" </dev/null 2>&1)"
    else
        err="$(rm -rf -- "$p" 2>&1)"
    fi
    if [[ -e "$p" || -L "$p" ]]; then
        log_failure "rm" "$p" "$err"
        return 1
    fi
    return 0
}

# Like confirm, but --yes never auto-approves (for irreversible deletions).
confirm_strict() {
    [[ -t 0 ]] || return 1
    printf '%s [y/N] ' "$1"
    local answer
    read -r answer
    [[ "$answer" == [yY] || "$answer" == [yY][eE][sS] ]]
}

scan_query() {
    python3 -c "import json, sys; d = json.loads(sys.argv[1]); $1" "$SCAN_JSON"
}

clear_screen
print_info "=== macOS Residual Application Data Cleaner ==="
if (( DRY_RUN_MODE )); then
    print_info "Mode: AUDIT & PREVIEW (Read-only. Use --clean to remove orphaned items)"
else
    print_info "Mode: CLEANUP (Interactive removal of orphaned files)"
fi

SCAN_SCRIPT='
import os, sys, plistlib, subprocess, re, json

installed_bundles = set()
installed_vendor_prefixes = set()
installed_names = set()
installed_words = set()
installed_raw_apps = []

HOME = os.path.expanduser("~")
LIB = os.path.join(HOME, "Library")
DOWNLOADS = os.path.realpath(os.path.join(HOME, "Downloads"))

def protected(path):
    rp = os.path.realpath(path)
    return rp == DOWNLOADS or rp.startswith(DOWNLOADS + os.sep) or DOWNLOADS.startswith(rp + os.sep)

def path_size(path):
    total = 0
    try:
        if os.path.islink(path):
            return 0
        if os.path.isdir(path):
            for r, _, fnames in os.walk(path):
                for f in fnames:
                    fp = os.path.join(r, f)
                    if not os.path.islink(fp):
                        try:
                            total += os.path.getsize(fp)
                        except Exception:
                            pass
        else:
            total = os.path.getsize(path)
    except Exception:
        return 0
    return total

search_dirs = [
    "/Applications",
    "/System/Applications",
    "/System/Library/CoreServices/Applications",
    os.path.expanduser("~/Applications"),
    "/Library/PreferencePanes",
    "/opt/homebrew/Caskroom"
]

for sdir in search_dirs:
    if not os.path.exists(sdir):
        continue
    for root, dirs, files in os.walk(sdir):
        for d in list(dirs):
            if d.endswith(".app") or d.endswith(".prefPane"):
                app_name = d.rsplit(".", 1)[0]
                installed_raw_apps.append(app_name)
                app_lower = app_name.lower()
                installed_names.add(app_lower)
                installed_names.add(re.sub(r"[^a-z0-9]", "", app_lower))
                for word in re.findall(r"[a-z0-9]+", app_lower):
                    if len(word) >= 3 and word not in {"app", "the", "for", "and", "pro", "lite"}:
                        installed_words.add(word)
                info_plist = os.path.join(root, d, "Contents", "Info.plist")
                if os.path.exists(info_plist):
                    try:
                        with open(info_plist, "rb") as f:
                            pl = plistlib.load(f)
                            bid = pl.get("CFBundleIdentifier")
                            if bid and isinstance(bid, str):
                                bid_lower = bid.lower()
                                installed_bundles.add(bid_lower)
                                for part in bid_lower.split("."):
                                    if len(part) >= 3 and part not in {"com", "org", "net", "io", "app", "mac"}:
                                        installed_words.add(part)
                                parts = bid_lower.split(".")
                                if len(parts) >= 2:
                                    installed_vendor_prefixes.add(".".join(parts[:2]))
                                if len(parts) >= 3:
                                    installed_vendor_prefixes.add(".".join(parts[:3]))
                    except Exception:
                        pass
                dirs.remove(d)

try:
    ps_out = subprocess.check_output(["ps", "-axo", "comm="], text=True)
    for line in ps_out.splitlines():
        base = os.path.basename(line.strip()).lower()
        if base:
            installed_names.add(base)
            installed_names.add(re.sub(r"[^a-z0-9]", "", base))
            for word in re.findall(r"[a-z0-9]+", base):
                if len(word) >= 3:
                    installed_words.add(word)
except Exception:
    pass

SYSTEM_WHITELIST = {
    "apple", "system", "icloud", "cloudkit", "callhistory", "knowledge", "fileprovider",
    "differentialprivacy", "passkit", "animoji", "gamekit", "geoservices", "familycircle",
    "coresimulator", "discrecording", "crashreporter", "baseband", "privacypreservingmeasurement",
    "diskimages", "locationaccess", "locationaccessstored", "amsdatamigrator", "arfilecache",
    "sharedimagecache", "tvapp", "byhost", "cups", "printingprefs", "preferences", "com.apple",
    "syncservices", "addressbook", "calendars", "reminders", "safari", "mail", "photos",
    "messages", "maps", "facetime", "notes", "music", "podcasts", "tv", "news", "stocks",
    "books", "home", "shortcuts", "siri", "voice", "keychain", "security", "quicklook",
    "spotlight", "metadata", "font", "fonts", "audio", "audiocache", "bluetooth", "network",
    "wifi", "sharing", "airdrop", "screentime", "accessibility", "universalaccess", "displays",
    "dock", "finder", "systemsettings", "systempreferences", "controlcenter", "notificationcenter",
    "notification", "distnoted", "cfnetwork", "containermanager", "containermetadata",
    "identityservices", "accounts", "phtphenotype", "menkaure", "trickplay", "lsmimagecache",
    "features_config", "gippseudonymousid", "datadog", "segment", "statsig", "tokenbucketratelimiter",
    "no_backup", "mbuseragent", "aaprofilepicture", "fsck_hfs", "installation", "clouddocs",
    "default.store", "icdd", "askpermissiond", "contextstoreagent", "pbs", "sharedfilelistd",
    "diagnostics_agent", "diagnosticreports", "assistant", "sentrycrash", "io.sentry",
    "kingfisher", "cctclearcutlogger", "electron", "electron-builder", "databases", "websitedata",
    "localstorage", "indexeddb", "gpucache", "code cache", "blob_storage", "default", "crashpad",
    "installer_telemetry", "intelligence", "mobilesync", "logging", "is.workflow.my.app", "mcxtools"
}

DEV_TOOLS = {
    "pip", "python", "typescript", "swift", "swiftpm", "jedi", "astro", "eas-cli", "eas",
    "yarn", "pnpm", "npm", "node", "bun", "deno", "rust", "cargo", "go", "golang", "docker",
    "git", "github", "gh", "brew", "homebrew", "vscode", "code", "antigravity", "cursor",
    "gemini", "figma", "slack", "discord", "logi", "logitech", "ghub", "g hub", "obs",
    "obs-studio", "temp-init", "simple-vid", "wally", "qt", "qtproject", "plausiblelabs",
    "frontend"
}

def is_safe_or_active(item_name):
    lower = item_name.lower().strip()
    # Team-ID prefixed Group Containers (e.g. UBF8T346G9.Office) belong to the vendor
    # of any installed app; Microsoft Team ID is UBF8T346G9.
    if lower.startswith("ubf8t346g9.") and any("microsoft" in b for b in installed_bundles):
        return True
    clean = re.sub(r"[^a-z0-9]", "", lower)
    if not clean:
        return True
    for prefix in SYSTEM_WHITELIST | DEV_TOOLS:
        if lower == prefix or lower.startswith(prefix) or prefix in lower or clean.startswith(prefix) or prefix in clean:
            return True
    for vprefix in installed_vendor_prefixes:
        if lower.startswith(vprefix):
            return True
    if lower in installed_bundles:
        return True
    for b in installed_bundles:
        if b in lower:
            return True
    for n in installed_names:
        if len(n) > 3 and (n in lower or n in clean):
            return True
    for w in installed_words:
        if w in lower or w in clean:
            return True
    return False

scan_roots = [
    os.path.join(LIB, "Application Support"),
    os.path.join(LIB, "Caches"),
    os.path.join(LIB, "Preferences"),
    os.path.join(LIB, "Preferences", "ByHost"),
    os.path.join(LIB, "Saved Application State"),
    os.path.join(LIB, "HTTPStorages"),
    os.path.join(LIB, "WebKit"),
    os.path.join(LIB, "Logs"),
    os.path.join(LIB, "Containers"),
    os.path.join(LIB, "Group Containers"),
    os.path.join(LIB, "Cookies"),
    os.path.join(LIB, "Application Scripts"),
    "/Library/Application Support",
    "/Library/Caches",
    "/Library/Preferences",
    "/Library/Logs"
]

orphaned_user_files = []

for uroot in scan_roots:
    try:
        entries = os.listdir(uroot)
    except Exception:
        continue
    for item in entries:
        full_path = os.path.join(uroot, item)
        if item.startswith(".") or item.lower().startswith("com.apple."):
            continue
        if protected(full_path):
            continue
        if re.match(r"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$", item):
            continue
        base_name = item
        for ext in [".savedState", ".plist", ".binarycookies", ".log"]:
            if base_name.endswith(ext):
                base_name = base_name[:-len(ext)]
        if not is_safe_or_active(base_name):
            orphaned_user_files.append({
                "path": full_path,
                "name": item,
                "location": uroot.replace(HOME, "~"),
                "size_bytes": path_size(full_path),
                "system": not full_path.startswith(HOME + os.sep)
            })

launch_roots = [
    os.path.expanduser("~/Library/LaunchAgents"),
    "/Library/LaunchAgents",
    "/Library/LaunchDaemons"
]

orphaned_launch_items = []

for lroot in launch_roots:
    if not os.path.exists(lroot):
        continue
    try:
        launch_items = os.listdir(lroot)
    except Exception:
        continue
    for item in launch_items:
        if not item.endswith(".plist") or item.startswith("com.apple."):
            continue
        full_path = os.path.join(lroot, item)
        prog = ""
        try:
            with open(full_path, "rb") as f:
                pl = plistlib.load(f)
                prog = pl.get("Program", "")
                if not prog:
                    args = pl.get("ProgramArguments", [])
                    if args and isinstance(args, list):
                        prog = args[0]
        except Exception:
            continue
        # Relative targets (resolved via PATH) and external volumes cannot be judged reliably.
        if not prog or not prog.startswith("/") or prog.startswith("/Volumes/"):
            continue
        if not os.path.exists(prog) and not prog.startswith("/usr/bin") and not prog.startswith("/bin"):
            orphaned_launch_items.append({
                "path": full_path,
                "name": item,
                "location": lroot.replace(os.path.expanduser("~"), "~"),
                "target": prog
            })

orphaned_receipts = []
try:
    pkgs = subprocess.check_output(["pkgutil", "--pkgs"], text=True).splitlines()
except Exception:
    pkgs = []

# All com.apple.* receipts are skipped: pkgutil --forget cannot remove them (e.g. SafariTechPreview
# fails with "Unknown error ... Code=2" and stays listed), and CLTools_SDK_* are empty stubs that
# ship with every CLT install. Add prefixes here only if they can actually be forgotten.
APPLE_CHECKED_RECEIPTS = ()

for pkg in pkgs:
    if pkg.startswith("com.apple.") and not pkg.startswith(APPLE_CHECKED_RECEIPTS):
        continue
    try:
        files = subprocess.check_output(["pkgutil", "--only-files", "--files", pkg], text=True).splitlines()
        info = subprocess.check_output(["pkgutil", "--pkg-info", pkg], text=True)
    except Exception:
        continue

    vol = "/"
    loc = ""
    for line in info.splitlines():
        if line.startswith("volume:"):
            vol = line.split(":", 1)[1].strip()
        elif line.startswith("location:"):
            loc = line.split(":", 1)[1].strip()
    prefix = os.path.join(vol, loc.lstrip("/"))

    # Bundle rule: a receipt that installs a top-level X.app is orphaned when X.app
    # is neither in the installed-app inventory nor present at its install location.
    top_apps = set()
    for f in files:
        parts = f.strip("/").split("/")
        rel = ""
        if len(parts) > 1 and parts[0] == "Applications":
            parts = parts[1:]
            rel = "Applications/"
        if parts and parts[0].endswith(".app"):
            top_apps.add((rel, parts[0][:-4]))
    if top_apps:
        installed_lower = {a.lower() for a in installed_raw_apps}
        bundle_present = False
        for rel, app_stem in top_apps:
            if app_stem.lower() in installed_lower or os.path.isdir(os.path.join(prefix, rel + app_stem + ".app")):
                bundle_present = True
                break
        if not bundle_present:
            orphaned_receipts.append(pkg)
        continue

    app_present = False
    pkg_lower = pkg.lower()
    for app in installed_raw_apps:
        app_stem = app.replace(".app", "").replace(" ", "").lower()
        if (len(app_stem) > 3 and app_stem in pkg_lower) or pkg_lower in app_stem:
            app_present = True
            break
    # Shared Microsoft components (fonts, frameworks, licensing) with no .app of their own
    if "microsoft" in pkg_lower and any(m in [a.lower() for a in installed_raw_apps] for m in ["microsoft word", "microsoft excel", "microsoft powerpoint", "onedrive", "microsoft teams"]):
        app_present = True
    if "docker" in pkg_lower and "docker" in installed_names:
        app_present = True
    if "enpass" in pkg_lower and "enpass" in installed_names:
        app_present = True

    if app_present:
        continue

    sample_files = [f for f in files if not f.endswith(".plist") and not f.endswith(".strings") and not f.endswith("Localizable.strings")]
    if not sample_files:
        sample_files = files[:10]
    else:
        sample_files = sample_files[:10]
    if not sample_files:
        continue  # metapackage without files: nothing to verify

    found_count = 0
    for f in sample_files:
        full_p = os.path.join(prefix, f.lstrip("/"))
        if os.path.exists(full_p):
            found_count += 1
            break

    if found_count == 0:
        orphaned_receipts.append(pkg)

leftovers = []

# Old versioned folders: siblings named like 1.2.3 under Application Support where a newer one exists
VERSION_RE = re.compile(r"^\d+(\.\d+)+$")

def version_key(name):
    return tuple(int(x) for x in name.split("."))

app_support = os.path.join(LIB, "Application Support")
base_depth = app_support.rstrip(os.sep).count(os.sep)
for root, dirs, _files in os.walk(app_support):
    if root.count(os.sep) - base_depth >= 4:
        dirs[:] = []
        continue
    dirs[:] = [d for d in dirs if not protected(os.path.join(root, d))]
    versions = sorted((d for d in dirs if VERSION_RE.match(d)), key=version_key)
    # Numeric siblings of an installed app may be data (profiles, SDKs): only treat orphaned parents as old installs.
    if len(versions) >= 2 and not is_safe_or_active(os.path.basename(root)):
        for old in versions[:-1]:
            old_path = os.path.join(root, old)
            leftovers.append({
                "kind": "old_version",
                "path": old_path,
                "name": old,
                "location": "~/Library/Application Support/" + os.path.relpath(root, app_support),
                "note": "newer: " + versions[-1],
                "size_bytes": path_size(old_path),
                "system": False,
                "trash": True
            })
    dirs[:] = [d for d in dirs if not VERSION_RE.match(d)]

# Broken symlinks left behind by uninstalled tools
for bin_dir in ("/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", os.path.join(HOME, ".local", "bin")):
    try:
        bin_names = sorted(os.listdir(bin_dir))
    except Exception:
        continue
    for n in bin_names:
        p = os.path.join(bin_dir, n)
        if os.path.islink(p) and not os.path.exists(p) and not os.readlink(p).startswith("/Volumes/"):
            leftovers.append({
                "kind": "broken_symlink",
                "path": p,
                "name": n,
                "location": bin_dir,
                "note": "-> " + os.readlink(p),
                "size_bytes": 0,
                "system": not os.access(bin_dir, os.W_OK),
                "trash": False
            })

# npm left under /opt/homebrew after the Homebrew node formula was removed
npm_lib = "/opt/homebrew/lib/node_modules/npm"
import shutil
if os.path.isdir(npm_lib) and not os.path.isdir("/opt/homebrew/Cellar/node") and shutil.which("node") is None:
    leftovers.append({
        "kind": "brew_leftover",
        "path": npm_lib,
        "name": "npm (lib/node_modules)",
        "location": "/opt/homebrew/lib/node_modules",
        "note": "Homebrew node is not installed; npm/npx stop working until reinstalled",
        "size_bytes": path_size(npm_lib),
        "system": False,
        "trash": True
    })
    for shim in ("/opt/homebrew/bin/npm", "/opt/homebrew/bin/npx"):
        if os.path.islink(shim) and os.path.realpath(shim).startswith(npm_lib + os.sep):
            leftovers.append({
                "kind": "brew_leftover",
                "path": shim,
                "name": os.path.basename(shim),
                "location": "/opt/homebrew/bin",
                "note": "-> " + os.readlink(shim),
                "size_bytes": 0,
                "system": not os.access("/opt/homebrew/bin", os.W_OK),
                "trash": True
            })

orphan_paths = {o["path"] for o in orphaned_user_files}

# Apple system caches that macOS protects (rm fails with "Operation not permitted")
APPLE_PROTECTED_CACHES = {"cloudkit", "familycircle", "familycircled"}

def kids(path, skip_apple=False):
    out = []
    try:
        names = sorted(os.listdir(path))
    except Exception:
        return out
    for n in names:
        if n.startswith("."):
            continue
        if skip_apple and (n.lower().startswith("com.apple.") or n.lower() in APPLE_PROTECTED_CACHES):
            continue
        fp = os.path.join(path, n)
        if fp in orphan_paths or protected(fp):
            continue
        out.append(fp)
    return out

def log_kids(root):
    out = []
    for fp in kids(root):
        if os.path.basename(fp) == "DiagnosticReports" and os.path.isdir(fp):
            out.extend(kids(fp))
        else:
            out.append(fp)
    return out

junk_defs = [
    ("user_caches", "User caches (active apps)", False, False, kids(os.path.join(LIB, "Caches"), True)),
    ("user_logs", "User logs & crash reports", False, False, log_kids(os.path.join(LIB, "Logs"))),
    ("xcode_devsupport", "Xcode iOS DeviceSupport (re-downloads on connect)", False, False, kids(os.path.join(LIB, "Developer", "Xcode", "iOS DeviceSupport"))),
    ("npm_cache", "npm cache (~/.npm/_cacache)", False, False, kids(os.path.join(HOME, ".npm", "_cacache"))),
    ("system_caches", "System caches (/Library/Caches)", True, False, kids("/Library/Caches", True)),
    ("system_logs", "System logs (/Library/Logs)", True, False, log_kids("/Library/Logs")),
    ("trash", "Trash (IRREVERSIBLE)", False, True, kids(os.path.join(HOME, ".Trash"))),
    ("ios_backups", "iOS device backups (IRREVERSIBLE)", False, True, kids(os.path.join(LIB, "Application Support", "MobileSync", "Backup")))
]

junk_items = []
for jid, label, system, irreversible, paths in junk_defs:
    if not paths:
        continue
    junk_items.append({
        "id": jid,
        "label": label,
        "system": system,
        "irreversible": irreversible,
        "paths": paths,
        "size_bytes": sum(path_size(x) for x in paths)
    })

tm_snapshots = []
try:
    tm_out = subprocess.check_output(["tmutil", "listlocalsnapshotdates", "/"], text=True, stderr=subprocess.DEVNULL)
    for line in tm_out.splitlines():
        if re.match(r"^\d{4}-\d{2}-\d{2}-\d{6}$", line.strip()):
            tm_snapshots.append(line.strip())
except Exception:
    pass

output_data = {
    "total_apps": len(installed_raw_apps),
    "total_bundles": len(installed_bundles),
    "orphaned_user_files": orphaned_user_files,
    "orphaned_launch_items": orphaned_launch_items,
    "orphaned_receipts": orphaned_receipts,
    "leftovers": leftovers,
    "junk_items": junk_items,
    "tm_snapshots": tm_snapshots
}

print(json.dumps(output_data))
'

print
print_info "[1/7] Active System & Application Inventory"
if ! command_exists python3; then
    print_error "Python 3 is required to inspect application bundles and package metadata."
    exit 1
fi

SCAN_JSON="$(python3 -c "$SCAN_SCRIPT" 2>/dev/null)"
if [[ -z "$SCAN_JSON" ]]; then
    print_error "Could not complete the system scan."
    exit 1
fi

TOTAL_APPS="$(python3 -c "import json, sys; d = json.loads(sys.argv[1]); print(d.get('total_apps', 0))" "$SCAN_JSON")"
TOTAL_BUNDLES="$(python3 -c "import json, sys; d = json.loads(sys.argv[1]); print(d.get('total_bundles', 0))" "$SCAN_JSON")"

print -r -- "  Active application bundles detected: $TOTAL_APPS"
print -r -- "  Registered bundle identifiers indexed: $TOTAL_BUNDLES"
print -r -- "  System & developer protection rules: Active"
print_success "Inventory discovery completed."

print
print_info "[2/7] Orphaned App Data (user & system Library, containers, caches, prefs)"

ORPHAN_FILES_COUNT="$(python3 -c "import json, sys; d = json.loads(sys.argv[1]); print(len(d.get('orphaned_user_files', [])))" "$SCAN_JSON")"
TOTAL_BYTES="$(python3 -c "import json, sys; d = json.loads(sys.argv[1]); print(sum(x.get('size_bytes', 0) for x in d.get('orphaned_user_files', [])))" "$SCAN_JSON")"

USER_ORPHAN_COUNT="$(scan_query "print(sum(1 for x in d['orphaned_user_files'] if not x['system']))")"
SYS_ORPHAN_COUNT="$(scan_query "print(sum(1 for x in d['orphaned_user_files'] if x['system']))")"

if (( ORPHAN_FILES_COUNT > 0 )); then
    printf '  %-50s %-12s %s\n' "Residual Item" "Size" "Location"
    printf '  %-50s %-12s %s\n' "--------------------------------------------------" "------------" "-----------------------------------"
    python3 -c "
import json, sys
d = json.loads(sys.argv[1])
for item in d.get('orphaned_user_files', []):
    size = item.get('size_bytes', 0)
    if size < 1024:
        s_str = f'{size} B'
    elif size < 1048576:
        s_str = f'{size/1024.0:.1f} KB'
    else:
        s_str = f'{size/1048576.0:.2f} MB'
    print(f\"  {item['name'][:48]:<50} {s_str:<12} {item['location']}\")
" "$SCAN_JSON"
    
    FORMATTED_SPACE="$(format_bytes "$TOTAL_BYTES")"
    print_warning "Total residual user items found: $ORPHAN_FILES_COUNT (Reclaimable space: $FORMATTED_SPACE)"
else
    print_success "No orphaned user library files were found. Clean!"
fi

print
print_info "[3/7] Orphaned LaunchAgents & LaunchDaemons"

ORPHAN_LAUNCH_COUNT="$(python3 -c "import json, sys; d = json.loads(sys.argv[1]); print(len(d.get('orphaned_launch_items', [])))" "$SCAN_JSON")"

if (( ORPHAN_LAUNCH_COUNT > 0 )); then
    printf '  %-45s %-20s %s\n' "Service Plist" "Location" "Missing Target Executable"
    printf '  %-45s %-20s %s\n' "---------------------------------------------" "--------------------" "-----------------------------------"
    python3 -c "
import json, sys
d = json.loads(sys.argv[1])
for item in d.get('orphaned_launch_items', []):
    print(f\"  {item['name'][:43]:<45} {item['location']:<20} {item['target']}\")
" "$SCAN_JSON"
    print_warning "Total orphaned background services found: $ORPHAN_LAUNCH_COUNT"
else
    print_success "No orphaned background services or daemons found. Clean!"
fi

print
print_info "[4/7] Orphaned macOS Package Receipts (pkgutil)"

ORPHAN_RECEIPTS_COUNT="$(python3 -c "import json, sys; d = json.loads(sys.argv[1]); print(len(d.get('orphaned_receipts', [])))" "$SCAN_JSON")"

if (( ORPHAN_RECEIPTS_COUNT > 0 )); then
    python3 -c "
import json, sys
d = json.loads(sys.argv[1])
for pkg in d.get('orphaned_receipts', []):
    print(f'  - {pkg}')
" "$SCAN_JSON"
    print_warning "Total orphaned package receipts found: $ORPHAN_RECEIPTS_COUNT"
else
    print_success "No orphaned package receipts found. Clean!"
fi

print
print_info "[5/7] Old App Versions, Broken Symlinks & Homebrew Leftovers"

LEFTOVER_COUNT="$(scan_query "print(len(d['leftovers']))")"
LEFTOVER_BYTES="$(scan_query "print(sum(x['size_bytes'] for x in d['leftovers']))")"

if (( LEFTOVER_COUNT > 0 )); then
    printf '  %-16s %-34s %-12s %s\n' "Kind" "Item" "Size" "Details"
    printf '  %-16s %-34s %-12s %s\n' "----------------" "----------------------------------" "------------" "-------"
    python3 -c "
import json, sys
d = json.loads(sys.argv[1])
for it in d['leftovers']:
    size = it['size_bytes']
    if size < 1024:
        s_str = f'{size} B'
    elif size < 1048576:
        s_str = f'{size/1024.0:.1f} KB'
    elif size < 1073741824:
        s_str = f'{size/1048576.0:.2f} MB'
    else:
        s_str = f'{size/1073741824.0:.2f} GB'
    print(f\"  {it['kind']:<16} {it['name'][:32]:<34} {s_str:<12} {it['location']} ({it['note']})\")
" "$SCAN_JSON"
    print_warning "Total leftovers found: $LEFTOVER_COUNT (Reclaimable space: $(format_bytes "$LEFTOVER_BYTES"))"
else
    print_success "No old app versions, broken symlinks or Homebrew leftovers found. Clean!"
fi

print
print_info "[6/7] General Junk (caches, logs, dev caches, Trash, backups, snapshots)"
print -r -- "  Protected (never touched): $DOWNLOADS_REAL"

JUNK_COUNT="$(scan_query "print(len(d['junk_items']))")"
JUNK_BYTES="$(scan_query "print(sum(x['size_bytes'] for x in d['junk_items']))")"
TM_COUNT="$(scan_query "print(len(d['tm_snapshots']))")"

if (( JUNK_COUNT > 0 )); then
    printf '  %-58s %-12s %s\n' "Category" "Size" "Items"
    printf '  %-58s %-12s %s\n' "----------------------------------------------------------" "------------" "-----"
    python3 -c "
import json, sys
d = json.loads(sys.argv[1])
for it in d['junk_items']:
    size = it['size_bytes']
    if size < 1024:
        s_str = f'{size} B'
    elif size < 1048576:
        s_str = f'{size/1024.0:.1f} KB'
    elif size < 1073741824:
        s_str = f'{size/1048576.0:.2f} MB'
    else:
        s_str = f'{size/1073741824.0:.2f} GB'
    print(f\"  {it['label'][:56]:<58} {s_str:<12} {len(it['paths'])}\")
" "$SCAN_JSON"
    print_warning "Total general junk: $JUNK_COUNT categories ($(format_bytes "$JUNK_BYTES"))"
else
    print_success "No general junk found. Clean!"
fi

if (( TM_COUNT > 0 )); then
    print_warning "Time Machine local snapshots: $TM_COUNT"
fi

print
print_info "[7/7] PATH hygiene (report only, nothing is edited)"
typeset -a PATH_ORDER=()
typeset -A PATH_SEEN_COUNT=()
for pdir in ${(s.:.)PATH}; do
    [[ -z "$pdir" ]] && continue
    [[ -z "${PATH_SEEN_COUNT[$pdir]:-}" ]] && PATH_ORDER+=("$pdir")
    PATH_SEEN_COUNT[$pdir]=$(( ${PATH_SEEN_COUNT[$pdir]:-0} + 1 ))
done
PATH_ISSUES=0
PATH_NO_SOURCE=0
for pdir in "${PATH_ORDER[@]}"; do
    pcount="${PATH_SEEN_COUNT[$pdir]}"
    pmissing=0
    [[ -d "$pdir" ]] || pmissing=1
    # Directories macOS itself puts on PATH (via /etc/paths.d) are expected to be absent
    case "$pdir" in
        /var/run/com.apple.security.cryptexd/*|/pkg/env/global/bin|/usr/ucb) pmissing=0 ;;
    esac
    (( pcount > 1 || pmissing )) || continue
    (( PATH_ISSUES++ ))
    pmsg=""
    (( pmissing )) && pmsg="missing"
    (( pcount > 1 )) && pmsg="${pmsg:+$pmsg, }appears $pcount times"
    print_warning "  $pdir ($pmsg)"
    psrc="$(grep -nF -e "$pdir" -e "${pdir/#$HOME/\$HOME}" "$HOME/.zshenv" "$HOME/.zprofile" "$HOME/.zshrc" "$HOME/.zlogin" "$HOME/.profile" 2>/dev/null | head -4)"
    if [[ -n "$psrc" ]]; then
        print -r -- "$psrc" | sed 's/^/      set in /'
    else
        (( PATH_NO_SOURCE++ ))
    fi
done
if (( PATH_ISSUES > 0 )); then
    if (( PATH_NO_SOURCE > 0 )); then
        print_info "Entries without a 'set in' line are not in your shell config: they come from the app that launched"
        print_info "this terminal (Orca, an IDE, an AI tool) or from a shell opened before your last rc change. Open a new"
        print_info "Terminal.app window to see your real PATH."
    fi
    print_info "Tip: add 'typeset -U path PATH' at the end of ~/.zshrc to drop duplicates automatically."
else
    print_success "PATH has no missing or duplicate entries. Clean!"
fi

print
print_info "=== Summary & Action Plan ==="

TOTAL_ITEMS=$(( ORPHAN_FILES_COUNT + ORPHAN_LAUNCH_COUNT + ORPHAN_RECEIPTS_COUNT + LEFTOVER_COUNT + JUNK_COUNT + TM_COUNT ))

if (( TOTAL_ITEMS == 0 )); then
    print_success "Your system is completely clean! No residual application data detected."
    exit 0
fi

if (( DRY_RUN_MODE )); then
    print_info "Audit complete: Found $ORPHAN_FILES_COUNT orphaned app data items, $ORPHAN_LAUNCH_COUNT background services, $ORPHAN_RECEIPTS_COUNT package receipts, $LEFTOVER_COUNT old-version/symlink/Homebrew leftovers, $JUNK_COUNT junk categories and $TM_COUNT local snapshots."
    print -r -- "To clean these items, run:"
    print -r -- "  ${GREEN}$0 --clean${NC}"
    if (( ORPHAN_RECEIPTS_COUNT > 0 )); then
        print
        print_info "Note on package receipts:"
        print -r -- "  Because package receipts are managed in the system database (/var/db/receipts/),"
        print -r -- "  you can forget them with sudo using the following command:"
        print
        # pkgutil --forget accepts a single package id per invocation
        printf "  for p in %s; do sudo pkgutil --forget \"\$p\"; done\n" "$(python3 -c "import json, sys; d = json.loads(sys.argv[1]); print(' '.join(d.get('orphaned_receipts', [])))" "$SCAN_JSON")"
    fi
    exit 0
fi

# Cleanup mode execution
if (( CLEAN_MODE )); then
    # 0. General junk (runs first so Trash emptying cannot remove this run's recoverable moves)
    if (( JUNK_COUNT > 0 )); then
        while IFS=$'\t' read -r -u3 jid jsys jirr jsize jcount jlabel; do
            jprompt="Delete $jcount items from '$jlabel' ($(format_bytes "$jsize"))?"
            (( jsys )) && jprompt="$jprompt (requires administrator privileges)"
            if (( jirr )); then
                confirm_strict "$jprompt" || { print_warning "Skipped: $jlabel"; continue }
            else
                confirm "$jprompt" || { print_warning "Skipped: $jlabel"; continue }
            fi
            jremoved=0
            jfailed=0
            while IFS= read -r -u4 jpath; do
                if remove_path "$jpath" "$jsys"; then
                    (( jremoved++ ))
                else
                    (( jfailed++ ))
                fi
            done 4< <(scan_query "[print(p) for i in d['junk_items'] if i['id'] == '$jid' for p in i['paths']]")
            if (( jfailed == 0 )); then
                print_success "$jlabel: removed $jremoved items."
            else
                print_warning "$jlabel: removed $jremoved items; $jfailed could not be removed."
            fi
        done 3< <(scan_query "[print('\t'.join([i['id'], '1' if i['system'] else '0', '1' if i['irreversible'] else '0', str(i['size_bytes']), str(len(i['paths'])), i['label']])) for i in d['junk_items']]")
    fi

    if (( TM_COUNT > 0 )); then
        if confirm_strict "Delete $TM_COUNT Time Machine local snapshots (requires administrator privileges)?"; then
            while IFS= read -r -u3 snap; do
                if (( EUID == 0 )); then
                    tm_err="$(tmutil deletelocalsnapshots "$snap" </dev/null 2>&1)"
                else
                    tm_err="$(sudo tmutil deletelocalsnapshots "$snap" </dev/null 2>&1)"
                fi
                (( $? != 0 )) && log_failure "tmutil deletelocalsnapshots" "$snap" "$tm_err"
            done 3< <(scan_query "[print(x) for x in d['tm_snapshots']]")
            print_success "Local snapshots deletion finished."
        else
            print_warning "Time Machine snapshots skipped."
        fi
    fi

    # 1. Clean User Space Residuals
    if (( USER_ORPHAN_COUNT > 0 )); then
        if confirm "Move $USER_ORPHAN_COUNT orphaned user files/caches to Trash?"; then
            TRASH_DIR="$HOME/.Trash/residual_apps_$(date +%Y%m%d_%H%M%S)"
            mkdir -p "$TRASH_DIR" || log_failure "mkdir" "$TRASH_DIR" "could not create Trash folder"
            CLEANED_COUNT=0
            FAILED_COUNT=0
            while IFS= read -r -u3 item_path; do
                [[ -z "$item_path" || ( ! -e "$item_path" && ! -L "$item_path" ) ]] && continue
                if is_protected_path "$item_path"; then
                    print_warning "Skipped protected path: $item_path"
                    continue
                fi
                mv_err="$(mv "$item_path" "$TRASH_DIR/${CLEANED_COUNT}_${item_path:t}" 2>&1)"
                if (( $? == 0 )); then
                    (( CLEANED_COUNT++ ))
                else
                    (( FAILED_COUNT++ ))
                    log_failure "mv to Trash" "$item_path" "$mv_err"
                fi
            done 3< <(scan_query "[print(x['path']) for x in d['orphaned_user_files'] if not x['system']]")
            print_success "Moved $CLEANED_COUNT items to Trash ($TRASH_DIR). Failed: $FAILED_COUNT."
        else
            print_warning "User residual cleanup skipped by user."
        fi
    fi

    # 1b. System-level residuals (/Library) - moved to Trash with admin privileges
    if (( SYS_ORPHAN_COUNT > 0 )); then
        if confirm "Move $SYS_ORPHAN_COUNT orphaned /Library items to Trash (requires administrator privileges)?"; then
            TRASH_DIR="${TRASH_DIR:-$HOME/.Trash/residual_apps_$(date +%Y%m%d_%H%M%S)}"
            mkdir -p "$TRASH_DIR" || log_failure "mkdir" "$TRASH_DIR" "could not create Trash folder"
            SYS_MOVED=0
            SYS_MOVE_FAILED=0
            while IFS= read -r -u3 item_path; do
                [[ -z "$item_path" || ( ! -e "$item_path" && ! -L "$item_path" ) ]] && continue
                if is_protected_path "$item_path"; then
                    print_warning "Skipped protected path: $item_path"
                    continue
                fi
                if (( EUID == 0 )); then
                    mv_err="$(mv "$item_path" "$TRASH_DIR/sys_${SYS_MOVED}_${item_path:t}" 2>&1)"
                else
                    mv_err="$(sudo mv "$item_path" "$TRASH_DIR/sys_${SYS_MOVED}_${item_path:t}" </dev/null 2>&1)"
                fi
                if (( $? == 0 )); then
                    (( SYS_MOVED++ ))
                else
                    (( SYS_MOVE_FAILED++ ))
                    log_failure "sudo mv to Trash" "$item_path" "$mv_err"
                fi
            done 3< <(scan_query "[print(x['path']) for x in d['orphaned_user_files'] if x['system']]")
            print_success "Moved $SYS_MOVED /Library items to Trash. Failed: $SYS_MOVE_FAILED."
        else
            print_warning "System residual cleanup skipped by user."
        fi
    fi

    # 2. Clean LaunchAgents & LaunchDaemons
    if (( ORPHAN_LAUNCH_COUNT > 0 )); then
        # 2a. User LaunchAgents (~/Library/LaunchAgents)
        USER_LAUNCH_ITEMS="$(python3 -c "import json, sys; d = json.loads(sys.argv[1]); [print(x['path']) for x in d.get('orphaned_launch_items', []) if x['location'].startswith('~')]" "$SCAN_JSON")"
        if [[ -n "$USER_LAUNCH_ITEMS" ]]; then
            if confirm "Move orphaned user LaunchAgents to Trash?"; then
                while IFS= read -r lpath; do
                    [[ -z "$lpath" || ! -e "$lpath" ]] && continue
                    launchctl bootout "gui/$(id -u)" "$lpath" >/dev/null 2>&1   # not loaded is expected
                    # Never fall back to rm: the user only agreed to move it to the Trash.
                    la_err="$(mv -n "$lpath" "$HOME/.Trash/$(date +%Y%m%d_%H%M%S)_${lpath:t}" 2>&1)"
                    if (( $? != 0 )) || [[ -e "$lpath" ]]; then
                        log_failure "mv LaunchAgent to Trash" "$lpath" "${la_err:-not moved}"
                    fi
                done <<< "$USER_LAUNCH_ITEMS"
                print_success "Orphaned user LaunchAgents processed."
            fi
        fi

        # 2b. System LaunchAgents/LaunchDaemons (/Library/...) - require admin privileges
        SYSTEM_LAUNCH_ITEMS="$(python3 -c "import json, sys; d = json.loads(sys.argv[1]); [print(x['path']) for x in d.get('orphaned_launch_items', []) if not x['location'].startswith('~')]" "$SCAN_JSON")"
        if [[ -n "$SYSTEM_LAUNCH_ITEMS" ]]; then
            SUDO_CMD=()
            (( EUID != 0 )) && SUDO_CMD=(sudo)
            if confirm "Unload and remove orphaned system LaunchAgents/LaunchDaemons (requires administrator privileges)?"; then
                SYS_REMOVED=0
                SYS_FAILED=0
                while IFS= read -r lpath; do
                    [[ -z "$lpath" || ! -e "$lpath" ]] && continue
                    if [[ "$lpath" == /Library/LaunchDaemons/* ]]; then
                        "${SUDO_CMD[@]}" launchctl bootout system "$lpath" </dev/null 2>/dev/null
                    else
                        launchctl bootout "gui/$(id -u)" "$lpath" </dev/null 2>/dev/null
                    fi
                    rm_err="$("${SUDO_CMD[@]}" rm -f "$lpath" </dev/null 2>&1)"
                    if (( $? == 0 )); then
                        (( SYS_REMOVED++ ))
                    else
                        (( SYS_FAILED++ ))
                        log_failure "rm" "$lpath" "$rm_err"
                    fi
                done <<< "$SYSTEM_LAUNCH_ITEMS"
                if (( SYS_FAILED == 0 )); then
                    print_success "Removed $SYS_REMOVED orphaned system background services."
                else
                    print_warning "Removed $SYS_REMOVED system services; $SYS_FAILED could not be removed."
                fi
            else
                print_warning "System background services cleanup skipped by user."
            fi
        fi
    fi

    # 2c. Old app versions, broken symlinks and Homebrew leftovers (directories and shims go to Trash, symlinks are removed)
    if (( LEFTOVER_COUNT > 0 )); then
        typeset -A LEFTOVER_LABEL=(old_version "old app versions" brew_leftover "leftover Homebrew npm files" broken_symlink "broken symlinks")
        for lkind in old_version brew_leftover broken_symlink; do
            lcount="$(scan_query "print(sum(1 for x in d['leftovers'] if x['kind'] == '$lkind'))")"
            (( lcount > 0 )) || continue
            if confirm "Remove $lcount ${LEFTOVER_LABEL[$lkind]}?"; then
                TRASH_DIR="${TRASH_DIR:-$HOME/.Trash/residual_apps_$(date +%Y%m%d_%H%M%S)}"
                mkdir -p "$TRASH_DIR" || log_failure "mkdir" "$TRASH_DIR" "could not create Trash folder"
                lmoved=0
                while IFS=$'\t' read -r -u3 lsys ltrash lpath; do
                    [[ -z "$lpath" || ( ! -e "$lpath" && ! -L "$lpath" ) ]] && continue
                    if is_protected_path "$lpath"; then
                        print_warning "Skipped protected path: $lpath"
                        continue
                    fi
                    if (( ltrash )); then
                        ldest="$TRASH_DIR/lo_${lmoved}_${lpath:t}"
                        if (( lsys && EUID != 0 )); then
                            l_err="$(sudo mv "$lpath" "$ldest" </dev/null 2>&1)"
                        else
                            l_err="$(mv "$lpath" "$ldest" 2>&1)"
                        fi
                    else
                        if (( lsys && EUID != 0 )); then
                            l_err="$(sudo rm -f -- "$lpath" </dev/null 2>&1)"
                        else
                            l_err="$(rm -f -- "$lpath" 2>&1)"
                        fi
                    fi
                    if [[ -e "$lpath" || -L "$lpath" ]]; then
                        log_failure "remove ${LEFTOVER_LABEL[$lkind]}" "$lpath" "$l_err"
                    else
                        (( lmoved++ ))
                    fi
                done 3< <(scan_query "[print('\t'.join(['1' if x['system'] else '0', '1' if x['trash'] else '0', x['path']])) for x in d['leftovers'] if x['kind'] == '$lkind']")
                print_success "Processed ${LEFTOVER_LABEL[$lkind]}: $lmoved removed."
            else
                print_warning "Skipped ${LEFTOVER_LABEL[$lkind]}."
            fi
        done
    fi

    # 3. Clean Package Receipts
    if (( ORPHAN_RECEIPTS_COUNT > 0 )); then
        RECEIPTS_LIST="$(python3 -c "import json, sys; d = json.loads(sys.argv[1]); print(' '.join(d.get('orphaned_receipts', [])))" "$SCAN_JSON")"
        if (( EUID == 0 )); then
            if confirm "Forget $ORPHAN_RECEIPTS_COUNT orphaned package receipts from macOS database?"; then
                for r_pkg in ${=RECEIPTS_LIST}; do
                    pk_err="$(pkgutil --forget "$r_pkg" 2>&1)"
                    (( $? != 0 )) && log_failure "pkgutil --forget" "$r_pkg" "$pk_err"
                done
                print_success "Package receipts processed."
            fi
        else
            print
            print_info "To remove the $ORPHAN_RECEIPTS_COUNT orphaned package receipts (requires administrator privileges), run:"
            # pkgutil --forget accepts a single package id per invocation
            print -r -- "  ${GREEN}for p in $RECEIPTS_LIST; do sudo pkgutil --forget \"\$p\"; done${NC}"
        fi
    fi

    print
    if (( ${#FAIL_LOG[@]} > 0 )); then
        print -r -- "${RED}=== ${#FAIL_LOG[@]} operation(s) FAILED ===${NC}"
        for f in "${FAIL_LOG[@]}"; do print -r -- "${RED}  - $f${NC}"; done
        print -r -- "${YELLOW}Failed items will show up again on the next audit.${NC}"
        print_warning "Cleanup finished WITH ERRORS."
        exit 1
    else
        print_success "Cleanup operations completed."
    fi
fi
