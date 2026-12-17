#!/bin/zsh

# Shared helpers for the macOS maintenance scripts.

if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-}" != "dumb" ]]; then
    readonly GREEN=$'\033[0;32m'
    readonly BLUE=$'\033[0;34m'
    readonly YELLOW=$'\033[1;33m'
    readonly RED=$'\033[0;31m'
    readonly NC=$'\033[0m'
else
    readonly GREEN=''
    readonly BLUE=''
    readonly YELLOW=''
    readonly RED=''
    readonly NC=''
fi

print_info() {
    print -r -- "${BLUE}$*${NC}"
}

print_success() {
    print -r -- "${GREEN}$*${NC}"
}

print_warning() {
    print -r -- "${YELLOW}$*${NC}" >&2
}

print_error() {
    print -r -- "${RED}$*${NC}" >&2
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

clear_screen() {
    if [[ -t 1 && -n "${TERM:-}" && "${TERM}" != "dumb" ]]; then
        clear
    fi
}

confirm() {
    local prompt="$1"

    if [[ "${AUTO_YES:-0}" == "1" ]]; then
        return 0
    fi

    if [[ ! -t 0 ]]; then
        return 1
    fi

    printf '%s [y/N] ' "$prompt"
    local answer
    read -r answer
    [[ "$answer" == [yY] || "$answer" == [yY][eE][sS] ]]
}

fetch_url() {
    local url="$1"

    curl \
        --fail \
        --silent \
        --show-error \
        --location \
        --connect-timeout 10 \
        --max-time 60 \
        --retry 2 \
        "$url"
}

is_valid_version() {
    [[ "$1" =~ '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$' ]]
}

version_is_newer() {
    local candidate="$1"
    local current="$2"

    autoload -Uz is-at-least
    ! is-at-least "$candidate" "$current"
}

# Exit status used by check-style scripts when an update is available (0 = up to date, 1 = error).
readonly EXIT_UPDATE_AVAILABLE=10

# require_curl <what>: exits 1 unless curl is available (used by scripts that query release feeds).
require_curl() {
    if ! command_exists curl; then
        print_error "Error: curl is required to check $1 releases."
        exit 1
    fi
}

print_check_usage() {
    print -r -- "Usage: $SCRIPT_NAME [--check] [--yes]"
    print -r -- "  --check  Only report whether an update is available."
    print -r -- "  --yes    Confirm the update or repair non-interactively."
    print -r -- "Exit status: 0 up to date or updated, 1 error, 2 usage, $EXIT_UPDATE_AVAILABLE update available (--check)."
}

# parse_check_args "$@": shared option parsing for the check-style manager scripts (manage_npm, manage_pnpm).
# Sets CHECK_ONLY and AUTO_YES; prints usage and exits on --help or invalid input.
parse_check_args() {
    CHECK_ONLY=0
    AUTO_YES=0
    while (( $# > 0 )); do
        case "$1" in
            -c|--check) CHECK_ONLY=1 ;;
            -y|--yes) AUTO_YES=1 ;;
            -h|--help) print_check_usage; exit 0 ;;
            *) print_error "Unknown option: $1"; print_check_usage >&2; exit 2 ;;
        esac
        shift
    done
    if (( AUTO_YES && CHECK_ONLY )); then
        print_error "--yes cannot be combined with --check."
        exit 2
    fi
}

# run_step <description> <command...>
# Runs the command with its output visible; on failure prints what failed and the exit status.
run_step() {
    local desc="$1"
    shift
    "$@"
    local rc=$?
    if (( rc != 0 )); then
        print_error "FAILED: $desc (exit status $rc)"
        print_error "  command: $*"
    fi
    return $rc
}
