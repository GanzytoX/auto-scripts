#!/bin/zsh

SCRIPT_DIR="${0:A:h}"
SCRIPT_NAME="${0:t}"
source "$SCRIPT_DIR/lib/common.zsh" || exit 1

# Output inventory warnings/notices to stdout so report redirections remain complete
print_warning() {
    print -r -- "${YELLOW}$*${NC}"
}

NO_PAUSE=0
SHOW_ALL=0

usage() {
    print -r -- "Usage: $SCRIPT_NAME [--no-pause] [--all]"
    print -r -- "  --no-pause  Run through all sections without prompting between steps."
    print -r -- "  --all       Include macOS system apps and system commands (hidden by default)."
    print -r -- "  -h, --help  Show this help message."
}

while (( $# > 0 )); do
    case "$1" in
        --no-pause)
            NO_PAUSE=1
        ;;
        --all)
            SHOW_ALL=1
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

prompt_continue() {
    if [[ ! -t 0 || ! -t 1 || "${AUTO_YES:-0}" == "1" || "${NO_PAUSE:-0}" == "1" ]]; then
        return 0
    fi
    print
    printf '%s' "${BLUE}Press [Enter] to continue to next section (or 'q' to quit)...${NC} "
    local response
    read -r response
    if [[ "$response" == [qQ] ]]; then
        print
        print_info "Inventory stopped by user."
        exit 0
    fi
}

clear_screen
print_info "=== Installed Software Inventory ==="

print
print_info "[1/9] macOS applications"
if ! APPLICATIONS_OUTPUT="$(system_profiler SPApplicationsDataType 2>/dev/null)"; then
    print_error "Could not list macOS applications."
    exit 1
fi

APPLICATIONS_LIST="$(print -r -- "$APPLICATIONS_OUTPUT" | awk '
function emit() {
    if (name != "") {
        print name "\t" version "\t" location
    }
}

/^    [^[:space:]].*:$/ {
    emit()
    name = $0
    sub(/^    /, "", name)
    sub(/:$/, "", name)
    version = "Unknown"
    location = "Unknown"
    next
}

/^      Version:/ {
    version = $0
    sub(/^      Version:[[:space:]]*/, "", version)
    next
}

/^      Location:/ {
    location = $0
    sub(/^      Location:[[:space:]]*/, "", location)
    next
}

END { emit() }
')"

# Hide macOS system apps, bundles nested inside other bundles and non-.app entries
# (e.g. Application Scripts folders) unless --all is given.
if (( ! SHOW_ALL )); then
    # Also hidden: helper apps other apps keep under ~/Library (updaters, agents, Roblox player),
    # Microsoft's shared updater, and build output of your own projects (.../target/<profile>/bundle/).
    APPLICATIONS_LIST="$(print -r -- "$APPLICATIONS_LIST" | awk -F'\t' -v home="$HOME" '
    $3 !~ /\.app$/ { next }
    $3 ~ /^\/System\// || $3 ~ /^\/Library\/Apple\// || $3 ~ /^\/Library\/Developer\// { next }
    $3 ~ /^\/Library\/Application Support\/Script Editor\// || $3 ~ /^\/Library\/Image Capture\// { next }
    $3 ~ /^\/Library\/Application Support\/Microsoft\// { next }
    index($3, home "/Library/") == 1 { next }
    $3 ~ /\/target\/(release|debug)\/bundle\// { next }
    $3 ~ /\.app\/.*\.app$/ { next }
    { print }
    ')"
    print -r -- "  (user-installed apps only; helper apps, build output and macOS system apps hidden; use --all to include them)"
fi

if [[ -n "$APPLICATIONS_LIST" ]]; then
    printf '  %-40s %-18s %s\n' "Application" "Version" "Location"
    printf '  %-40s %-18s %s\n' "----------------------------------------" "------------------" "------------------------------"
    while IFS=$'\t' read -r application_name application_version application_location; do
        printf '  %-40s %-18s %s\n' "$application_name" "$application_version" "$application_location"
    done <<< "$APPLICATIONS_LIST"
    print_success "Total applications: $(print -r -- "$APPLICATIONS_LIST" | wc -l | tr -d ' ')"
else
    print_warning "No macOS applications were found."
fi

prompt_continue

print
print_info "[2/9] Homebrew formulae"
if command_exists brew; then
    if ! FORMULAE_LIST="$(brew list --formula --versions 2>/dev/null)"; then
        print_warning "Could not list Homebrew formulae."
        FORMULAE_LIST=""
    fi
    if [[ -n "$FORMULAE_LIST" ]]; then
        print -r -- "$FORMULAE_LIST" | sort
        print_success "Total formulae: $(print -r -- "$FORMULAE_LIST" | wc -l | tr -d ' ')"
    else
        print_warning "No Homebrew formulae installed."
    fi
else
    print_warning "Homebrew is not installed or is not available in PATH."
fi

prompt_continue

print
print_info "[3/9] Homebrew casks"
if command_exists brew; then
    if ! CASKS_LIST="$(brew list --cask --versions 2>/dev/null)"; then
        print_warning "Could not list Homebrew casks."
        CASKS_LIST=""
    fi
    if [[ -n "$CASKS_LIST" ]]; then
        print -r -- "$CASKS_LIST" | sort
        print_success "Total casks: $(print -r -- "$CASKS_LIST" | wc -l | tr -d ' ')"
    else
        print_warning "No Homebrew casks installed."
    fi
else
    print_warning "Homebrew is not installed or is not available in PATH."
fi

prompt_continue

print
print_info "[4/9] PATH directories"
PATH_DIRECTORIES=()
typeset -A SEEN_PATH_DIRECTORIES
typeset -A PATH_COUNT
PATH_ENTRY_TOTAL=0
PATH_MISSING_TOTAL=0
for path_directory in ${(s.:.)PATH}; do
    [[ -z "$path_directory" ]] && continue
    (( PATH_ENTRY_TOTAL++ ))
    PATH_COUNT[$path_directory]=$(( ${PATH_COUNT[$path_directory]:-0} + 1 ))
    [[ -n "${SEEN_PATH_DIRECTORIES[$path_directory]:-}" ]] && continue
    SEEN_PATH_DIRECTORIES[$path_directory]=1
    PATH_DIRECTORIES+=("$path_directory")
done

for path_directory in "${PATH_DIRECTORIES[@]}"; do
    duplicate_note=""
    (( ${PATH_COUNT[$path_directory]} > 1 )) && duplicate_note=" (x${PATH_COUNT[$path_directory]})"
    if [[ -d "$path_directory" ]]; then
        print -r -- "  [available] $path_directory$duplicate_note"
    elif [[ "$path_directory" == /var/run/com.apple.security.cryptexd/* || "$path_directory" == /pkg/env/global/bin ]]; then
        # Added by macOS itself (/etc/paths.d); these directories are expected to be absent
        print -r -- "  [system]    $path_directory$duplicate_note"
    else
        (( PATH_MISSING_TOTAL++ ))
        print_warning "  [missing]   $path_directory$duplicate_note"
    fi
done
print_success "Total PATH directories: ${#PATH_DIRECTORIES[@]} unique of $PATH_ENTRY_TOTAL entries ($(( PATH_ENTRY_TOTAL - ${#PATH_DIRECTORIES[@]} )) duplicates, $PATH_MISSING_TOTAL missing)"

prompt_continue

print
print_info "[5/9] Executables available in PATH"
rehash
(( ! SHOW_ALL )) && print -r -- "  (macOS system commands hidden; use --all to include them)"
PATH_COMMAND_TOTAL=0
for command_name in ${(ko)commands}; do
    command_path="${commands[$command_name]}"
    # Skip directories and non-executable files that happen to live in a PATH directory
    [[ -f "$command_path" && -x "$command_path" ]] || continue
    if (( ! SHOW_ALL )); then
        case "$command_path" in
            /usr/bin/*|/bin/*|/usr/sbin/*|/sbin/*|/System/*|/Library/Apple/*) continue ;;
        esac
        # rustup proxies (cargo-fmt, rustfmt, rls, ...) are hardlinks of rustup: keep only the main entry points
        if [[ "$command_path" == "$HOME/.cargo/bin/"* && -e "$HOME/.cargo/bin/rustup" && "$command_path" -ef "$HOME/.cargo/bin/rustup" ]]; then
            case "$command_name" in cargo|rustc|rustup) ;; *) continue ;; esac
        fi
    fi
    printf '  %-32s %s\n' "$command_name" "$command_path"
    (( PATH_COMMAND_TOTAL++ ))
done
if (( PATH_COMMAND_TOTAL > 0 )); then
    print_success "Total commands in PATH: $PATH_COMMAND_TOTAL"
else
    print_warning "No executable commands were found in PATH."
fi

prompt_continue

print
print_info "[6/9] macOS package receipts"
if ! PACKAGE_RECEIPTS_RAW="$(pkgutil --pkgs 2>/dev/null)"; then
    print_warning "Could not list macOS package receipts."
    PACKAGE_RECEIPTS_RAW=""
fi
PACKAGE_RECEIPTS="$(print -r -- "$PACKAGE_RECEIPTS_RAW" | sort)"
if [[ -n "$PACKAGE_RECEIPTS" ]]; then
    print -r -- "$PACKAGE_RECEIPTS"
    print_success "Total package receipts: $(print -r -- "$PACKAGE_RECEIPTS" | wc -l | tr -d ' ')"
else
    print_warning "No macOS package receipts were found."
fi

prompt_continue

print
print_info "[7/9] Selected command versions"
print -r -- "  PATH: $PATH_ENTRY_TOTAL entries (${#PATH_DIRECTORIES[@]} unique), see section 4"
xcode-select -p >/dev/null 2>&1 && CLT_OK=1 || CLT_OK=0
for tool_name in brew git node npm pnpm python3 ruby swift clang docker kubectl; do
    if command_exists "$tool_name"; then
        tool_path="$(command -v "$tool_name")"
        # /usr/bin tools are Apple shims that pop up an install dialog without Command Line Tools.
        if [[ "$tool_path" == /usr/bin/* ]] && (( ! CLT_OK )); then
            printf '  %-12s %-36s %s\n' "$tool_name" "Needs Command Line Tools (not run)" "$tool_path"
            continue
        fi
        if [[ "$tool_name" == "kubectl" ]]; then
            # --client only: a plain `kubectl version` contacts the cluster and can hang.
            tool_version="$(kubectl version --client 2>/dev/null | sed -n '1p')"
        else
            tool_version="$("$tool_name" --version 2>/dev/null | sed -n '1p')"
        fi
        [[ -z "$tool_version" ]] && tool_version="Version unavailable"
        printf '  %-12s %-36s %s\n' "$tool_name" "$tool_version" "$tool_path"
    fi
done

if [[ -x /usr/bin/git ]] && (( CLT_OK )) && [[ "$(command -v git)" != /usr/bin/git ]]; then
    system_git_version="$(/usr/bin/git --version 2>/dev/null)"
    printf '  %-12s %-36s %s\n' "system git" "$system_git_version" "/usr/bin/git"
fi

prompt_continue

print
print_info "[8/9] Global Node.js packages"
for package_manager in npm pnpm; do
    if command_exists "$package_manager"; then
        print -r -- "  --- $package_manager ---"
        pm_out="$("$package_manager" list --global --depth=0 2>&1)"; pm_rc=$?
        [[ -n "$pm_out" ]] && print -r -- "$pm_out" | sed 's/^/  /'
        (( pm_rc == 0 )) || print_warning "$package_manager list exited with status $pm_rc (it may report dependency problems)."
    else
        print_warning "$package_manager is not installed or is not available in PATH."
    fi
done

prompt_continue

print
print_info "[9/9] Python packages"
if command_exists python3; then
    if python3 -m pip --version >/dev/null 2>&1; then
        python3 -m pip list --disable-pip-version-check 2>&1 | sed 's/^/  /'
    else
        print_warning "pip is not available for the active Python 3 installation."
    fi
else
    print_warning "Python 3 is not installed or is not available in PATH."
fi

print
print_success "Installed software inventory complete."