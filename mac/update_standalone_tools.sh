#!/bin/zsh

SCRIPT_DIR="${0:A:h}"
SCRIPT_NAME="${0:t}"
source "$SCRIPT_DIR/lib/common.zsh" || exit 1

AUTO_YES=0
DRY_RUN=0
ONLY=""
VERBOSE=0

# Registry: name|binary|update command|version command
# The version command must report what the update actually changes
# (rustup updates the rustc toolchain, not the rustup binary itself).
typeset -a TOOLS=(
    "codex|codex|codex update|codex --version"
    "agy|agy|agy update|agy --version"
    "rustup|rustup|rustup update|rustc --version"
    "uv|uv|uv tool upgrade --all|uv tool list"
)

usage() {
    print -r -- "Usage: $SCRIPT_NAME [--yes] [--dry-run] [--only <name>] [--verbose]"
    print -r -- "  --verbose      Show each tool's full output (default: only on failure)."
    print -r -- "  --only <name>  Update just one tool (${(j:, :)${(@)TOOLS%%\|*}})."
}

while (( $# > 0 )); do
    case "$1" in
        -y|--yes) AUTO_YES=1 ;;
        -n|--dry-run) DRY_RUN=1 ;;
        -v|--verbose) VERBOSE=1 ;;
        --only)
            if [[ -z "${2:-}" ]]; then print_error "--only requires a tool name"; usage >&2; exit 2; fi
            ONLY="$2"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) print_error "Unknown option: $1"; usage >&2; exit 2 ;;
    esac
    shift
done

typeset -a FAIL_LOG=()
# log_failure <action> <target> <error output>
log_failure() {
    local err="${3//$'\n'/ | }"
    [[ -z "$err" ]] && err="(no error output)"
    FAIL_LOG+=("$1: $2 -> $err")
    print_error "  FAILED: $1: $2"
    print_error "    reason: $err"
}

finish() {
    print
    if (( ${#FAIL_LOG[@]} > 0 )); then
        print_error "=== ${#FAIL_LOG[@]} operation(s) FAILED ==="
        local f
        for f in "${FAIL_LOG[@]}"; do print_error "  - $f"; done
        exit 1
    fi
    exit 0
}

tool_version() {
    local out
    out="$(eval "$1" 2>&1)" || true
    out="${out//$'\n'/; }"
    print -r -- "${out:-unknown}"
}

# update_status <name>: prints "yes" (update available), "no" (up to date) or "unknown" (cannot tell).
update_status() {
    case "$1" in
        rustup)
            local out
            # rustup check exits non-zero when updates are available, so parse the output instead.
            out="$(rustup check 2>&1)"
            if [[ -z "$out" ]]; then print unknown
            elif [[ "$out" == *"Update available"* ]]; then print yes
            else print no; fi ;;
        codex)
            local cur latest
            cur="$(codex --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
            latest="$(curl -fsSL --max-time 10 https://api.github.com/repos/openai/codex/releases/latest 2>/dev/null \
                | grep -m1 '"tag_name"' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
            if [[ -z "$cur" || -z "$latest" ]]; then print unknown
            elif [[ "$cur" == "$latest" ]]; then print no
            else print yes; fi ;;
        *) print unknown ;;   # agy and uv have no check mode
    esac
}

clear_screen
print_info "=== Standalone Tools Update ==="

BREW_PREFIX=""
command_exists brew && BREW_PREFIX="$(brew --prefix 2>/dev/null)"

if [[ -n "$ONLY" && ${#${(M)TOOLS:#${ONLY}\|*}} -eq 0 ]]; then
    print_error "Unknown tool: $ONLY"
    usage >&2
    exit 2
fi

# Select tools that are installed and not owned by Homebrew.
typeset -a PLAN=()
NEED_CONFIRM=0
for entry in "${TOOLS[@]}"; do
    name="${entry%%|*}"
    rest="${entry#*|}"
    bin="${rest%%|*}"
    [[ -n "$ONLY" && "$name" != "$ONLY" ]] && continue

    bin_path="$(command -v "$bin" 2>/dev/null)"
    if [[ -z "$bin_path" ]]; then
        print_warning "Skipping $name: '$bin' is not installed."
        continue
    fi
    real_path="${bin_path:A}"
    if [[ -n "$BREW_PREFIX" && ( "$bin_path" == "$BREW_PREFIX"/* || "$real_path" == "$BREW_PREFIX"/* ) ]]; then
        print_warning "Skipping $name: managed by Homebrew ($bin_path)."
        continue
    fi
    upd="$(update_status "$name")"
    if [[ "$upd" == no ]]; then
        print_success "$name is already up to date."
        continue
    fi
    if [[ "$upd" == unknown ]]; then
        print_warning "$name: cannot check beforehand; its own updater will decide."
    else
        NEED_CONFIRM=1
        print_info "$name: update available."
    fi
    PLAN+=("$entry")
done

if (( ${#PLAN[@]} == 0 )); then
    print_success "Nothing to update."
    exit 0
fi

print
print_info "Tools to update:"
for entry in "${PLAN[@]}"; do
    parts=("${(@s:|:)entry}")
    print -r -- "  - ${parts[1]}: ${parts[3]}"
done
print

if (( DRY_RUN )); then
    print_info "Dry run: nothing was executed."
    exit 0
fi

# Only ask when a known update is pending; tools that self-check just run.
if (( NEED_CONFIRM )) && ! confirm "Update these tools?"; then
    print_success "No tools were changed."
    exit 0
fi

for entry in "${PLAN[@]}"; do
    parts=("${(@s:|:)entry}")
    name="${parts[1]}"; cmd="${parts[3]}"; vcmd="${parts[4]}"

    print_info "Updating $name..."
    before="$(tool_version "$vcmd")"
    LOG="$(mktemp -t standalone-update)"
    if (( VERBOSE )); then
        eval "$cmd" 2>&1 | tee "$LOG"
    else
        eval "$cmd" > "$LOG" 2>&1
    fi
    if (( ${pipestatus[1]} == 0 )); then
        after="$(tool_version "$vcmd")"
        if [[ "$before" == "$after" ]]; then
            print_success "  $name already up to date ($after)"
        else
            print_success "  $name: $before -> $after"
        fi
    else
        (( VERBOSE )) || cat "$LOG"
        log_failure "$cmd" "$name" "$(tail -3 "$LOG")"
    fi
    rm -f "$LOG"
done

if (( ${#FAIL_LOG[@]} == 0 )); then
    print_success "Standalone tools update completed successfully."
fi
finish
