#!/bin/bash

# This installer is written for bash. It's safe to *run it from zsh* (it will execute via bash
# thanks to the shebang), but users sometimes invoke it as `zsh ./script.sh` or `source ./script.sh`.
# - If sourced, bail out (sourcing would pollute the current shell and can break it).
# - If invoked by a non-bash shell, re-exec with bash before hitting bash-specific builtins.

##############################
# Logging / Errors            #
##############################
# Note: LOGFILE and LOGS_DIR are set during bootstrap_filesystem based on DAPPNODE_DIR
# Early definition allows these functions to be used throughout the script.

log() {
    # LOGFILE is created after dir bootstrap; until then we just print to stdout.
    if [[ -n "${LOGFILE:-}" && -d "${LOGS_DIR:-}" ]]; then
        printf '%s\n' "[INFO] $*" | tee -a "$LOGFILE"
    else
        printf '%s\n' "[INFO] $*"
    fi
}

warn() {
    # LOGFILE is created after dir bootstrap; until then we just print to stdout.
    if [[ -n "${LOGFILE:-}" && -d "${LOGS_DIR:-}" ]]; then
        printf '%s\n' "[WARN] $*" | tee -a "$LOGFILE"
    else
        printf '%s\n' "[WARN] $*"
    fi
}

error() {
    # LOGFILE is created after dir bootstrap; until then we just print to stdout.
    if [[ -n "${LOGFILE:-}" && -d "${LOGS_DIR:-}" ]]; then
        printf '%s\n' "[ERROR] $*" | tee -a "$LOGFILE"
    else
        printf '%s\n' "[ERROR] $*"
    fi
}

die() {
    # LOGFILE is created after dir bootstrap; until then we just print to stdout.
    if [[ -n "${LOGFILE:-}" && -d "${LOGS_DIR:-}" ]]; then
        printf '%s\n' "[ERROR] $*" | tee -a "$LOGFILE"
    else
        printf '%s\n' "[ERROR] $*"
    fi
    exit 1
}

##############################
# Script Guards               #
##############################

if (return 0 2>/dev/null); then
    die "This script must be executed, not sourced. Run: bash $0"
fi

if [ -z "${BASH_VERSION:-}" ]; then
    exec /usr/bin/env bash "$0" "$@"
fi

set -Eeuo pipefail

# Any command that fails stops the script: say which one. In a subshell the error is reported by its parent
trap '[ "$BASH_SUBSHELL" -ne 0 ] || die "Stopped at line $LINENO: $BASH_COMMAND"' ERR

# Optional env inputs (avoid unbound-variable errors under `set -u`)
: "${UPDATE:=false}"
: "${STATIC_IP:=}"
: "${LOCAL_PROFILE_PATH:=}"
: "${MINIMAL:=false}"
: "${LITE:=false}"
: "${PACKAGES:=}"

# Enable alias expansion in non-interactive bash scripts.
# Required so commands like `dappnode_wireguard` (defined as aliases in `.dappnode_profile`) work.
shopt -s expand_aliases

usage() {
    cat <<'EOF'
Usage: dappnode_install.sh [options]

Options:
  --update                      Update the dappmanager if there is a newer version (equivalent: UPDATE=true)
  --static-ip <ipv4>            Set a static IP (equivalent: STATIC_IP=...)
  --local-profile-path <path>   Use a local .dappnode_profile instead of downloading (equivalent: LOCAL_PROFILE_PATH=...)
  --ipfs-endpoint <url>         Override IPFS gateway endpoint (equivalent: IPFS_ENDPOINT=...)
  --profile-url <url>           Override profile download URL (equivalent: PROFILE_URL=...)
  --minimal                     Install only BIND DAPPMANAGER NOTIFICATIONS PREMIUM (equivalent: MINIMAL=true)
  --lite                        Install reduced package set: BIND VPN WIREGUARD DAPPMANAGER NOTIFICATIONS PREMIUM (equivalent: LITE=true)
  --packages <list>             Override package selection (comma or space separated), e.g. BIND,IPFS,VPN
  -h, --help                    Show this help

On a host that already has DAppNode, packages that are installed are not changed, whatever their version, and their settings
are kept. The installer only:
  - installs the packages asked for with --packages, --lite or --minimal that are not installed
  - restores the compose files that are missing or not valid
  - updates the dappmanager, with --update
  - starts what it installed or updated, and BIND and the dappmanager if they are not running
To reset the settings of a package remove its container and its compose file, and run the installer with --packages <name>

Environment variables (also supported):
        UPDATE, STATIC_IP, LOCAL_PROFILE_PATH, IPFS_ENDPOINT, PROFILE_URL, MINIMAL, LITE, PACKAGES

Exit codes:
  0  Done
  1  Stopped, the last lines say why. Run the installer again to complete it
  3  Finished, but the packages of the last lines did not start or could not be repaired
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --update)
                UPDATE=true
                shift
                ;;
            --static-ip)
                [[ $# -ge 2 ]] || die "--static-ip requires an IPv4 argument"
                STATIC_IP="$2"
                shift 2
                ;;
            --local-profile-path)
                [[ $# -ge 2 ]] || die "--local-profile-path requires a path argument"
                LOCAL_PROFILE_PATH="$2"
                shift 2
                ;;
            --ipfs-endpoint)
                [[ $# -ge 2 ]] || die "--ipfs-endpoint requires a URL argument"
                IPFS_ENDPOINT="$2"
                shift 2
                ;;
            --profile-url)
                [[ $# -ge 2 ]] || die "--profile-url requires a URL argument"
                PROFILE_URL="$2"
                shift 2
                ;;
            --minimal)
                MINIMAL=true
                shift
                ;;
            --lite)
                LITE=true
                shift
                ;;
            --packages)
                [[ $# -ge 2 ]] || die "--packages requires a package list argument"
                PACKAGES="$2"
                shift 2
                ;;
            --packages=*)
                PACKAGES="${1#*=}"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            --)
                shift
                break
                ;;
            *)
                die "Unknown option: $1 (use --help)"
                ;;
        esac
    done
}

validate_install_mode() {
    if [[ "${MINIMAL}" == "true" && "${LITE}" == "true" ]]; then
        die "--minimal and --lite are mutually exclusive"
    fi
}

require_cmd() {
    local cmd="$1"
    command -v "$cmd" >/dev/null 2>&1 || die "Missing required command: $cmd"
}

require_downloader() {
    if command -v curl >/dev/null 2>&1; then
        return 0
    fi
    if command -v wget >/dev/null 2>&1; then
        return 0
    fi
    die "Missing required downloader: install curl or wget"
}

check_prereqs() {
    if ! command -v docker >/dev/null 2>&1; then
        die "Docker is not installed. Install Docker first, then re-run this installer."
    fi

    # Docker CLI may exist while the daemon is stopped/unreachable.
    if ! docker info >/dev/null 2>&1; then
        die "Docker is installed but not running (or not reachable). Start Docker and try again."
    fi

    require_downloader

    # Ensure compose is available (Docker Desktop / modern docker engine)
    if ! docker compose version >/dev/null 2>&1; then
        die "Docker Compose not available (expected: 'docker compose'). Update Docker or install the compose plugin."
    fi
}

# First and last line of a value, without carriage returns or surrounding spaces.
# No pipe on purpose: "printf ... | head -n 1" fails when head exits before printf
# has written the next line, and with "set -e" that ends the install.
first_line() {
    local line="${1%%$'\n'*}"
    line="${line//$'\r'/}"
    line="${line#"${line%%[![:space:]]*}"}"
    printf '%s' "${line%"${line##*[![:space:]]}"}"
}

last_line() {
    local line="${1##*$'\n'}"
    printf '%s' "${line//$'\r'/}"
}

# Wait until dappmanager publishes INTERNAL_IP via its local HTTP endpoint.
# Runs the curl inside the provided container and returns an error on timeout.
# Usage: wait_for_internal_ip <container_name> [timeout_seconds] [initial_sleep_seconds] [final_sleep_seconds]
wait_for_internal_ip() {
    local container_name="$1"
    local timeout_seconds="${2:-120}"
    local initial_sleep_seconds="${3:-10}"
    local final_sleep_seconds="${4:-2}"
    local internal_ip_url="http://127.0.0.1/global-envs/INTERNAL_IP"
    local hostname_url="http://127.0.0.1/global-envs/HOSTNAME"

    log "Waiting for dappmanager to publish INTERNAL_IP and HOSTNAME..."
    sleep "$initial_sleep_seconds"

    local start_seconds internal_http_code internal_value internal_result
    local hostname_http_code hostname_value hostname_result
    start_seconds=$SECONDS
    internal_http_code=""
    internal_value=""
    hostname_http_code=""
    hostname_value=""
    local retry_count=0

    while true; do
        if (( SECONDS - start_seconds >= timeout_seconds )); then
            error "Timed out after ${timeout_seconds}s waiting for INTERNAL_IP and HOSTNAME from dappmanager (expected HTTP 200 with non-empty values). Last seen: INTERNAL_IP code=${internal_http_code:-?} value=${internal_value:-<empty>}; HOSTNAME code=${hostname_http_code:-?} value=${hostname_value:-<empty>}"
            return 1
        fi

        # Must be executed inside the dappmanager container.
        # Return format is:
        #   <body>\n<http_code>
        # Parse in bash (not inside container sh) to avoid shell portability issues.

        internal_result="$(
            docker exec -i "$container_name" sh -lc "curl -sS -w '\n%{http_code}' '$internal_ip_url' 2>/dev/null || true" 2>/dev/null || true
        )"
        internal_http_code="$(last_line "$internal_result")"
        internal_value="$(first_line "$internal_result")"

        hostname_result="$(
            docker exec -i "$container_name" sh -lc "curl -sS -w '\n%{http_code}' '$hostname_url' 2>/dev/null || true" 2>/dev/null || true
        )"
        hostname_http_code="$(last_line "$hostname_result")"
        hostname_value="$(first_line "$hostname_result")"

        if [[ "$internal_http_code" == "200" && -n "$internal_value" && "$internal_value" != "null" && "$hostname_http_code" == "200" && -n "$hostname_value" && "$hostname_value" != "null" ]]; then
            sleep "$final_sleep_seconds" # Extra buffer to ensure values are fully propagated before we proceed
            log "INTERNAL_IP is ready: $internal_value"
            log "HOSTNAME is ready: $hostname_value"
            return 0
        fi

        retry_count=$((retry_count + 1))
        if (( retry_count % 5 == 1 )); then
            log "INTERNAL_IP/HOSTNAME not ready yet (INTERNAL_IP code=${internal_http_code:-?}, HOSTNAME code=${hostname_http_code:-?}). Retrying..."
        fi
        sleep 2
    done
}

# Dappnode cannot work without these two: check that they stay up, and that the dappmanager is ready
check_core_running() {
    local container="DAppNodeCore-dappmanager.dnp.dappnode.eth"

    if [[ " ${FAILED_PKGS[*]-}" != *" DAPPMANAGER did"* ]]; then
        if ! is_running DAPPMANAGER || ! wait_for_internal_ip "$container" 120 20 10 || ! is_running DAPPMANAGER; then
            FAILED_PKGS+=("DAPPMANAGER is not ready. Check its logs with: docker logs ${container}")
        fi
    fi
    if [[ " ${PKGS[*]} " == *" BIND "* && " ${FAILED_PKGS[*]-}" != *" BIND did"* ]] && ! is_running BIND; then
        FAILED_PKGS+=("BIND is not running. Check its logs with: docker logs DAppNodeCore-bind.dnp.dappnode.eth")
    fi
}

# Print VPN access credentials (Wireguard + OpenVPN) after core has started.
# Works on both Linux and macOS as long as the relevant containers are running.
print_vpn_access_credentials() {
    local localhost_flag=()
    local has_wireguard=false
    local has_vpn=false
    local pkg

    if $IS_MACOS; then
        localhost_flag=(--localhost)
    fi

    for pkg in "${PKGS[@]}"; do
        if [[ "$pkg" == "WIREGUARD" ]]; then
            has_wireguard=true
        elif [[ "$pkg" == "VPN" ]]; then
            has_vpn=true
        fi
    done

    if [[ "$has_wireguard" != "true" && "$has_vpn" != "true" ]]; then
        log "No VPN package selected (VPN/WIREGUARD). Skipping credentials output."
        return 0
    fi

    log ""
    log "##############################################"
    log "#      DAppNode VPN Access Credentials        #"
    log "##############################################"
    log ""
    log "Your DAppNode is ready! Connect using your preferred VPN client."
    log "Choose either Wireguard (recommended) or OpenVPN and import the"
    log "credentials below into your VPN app to access your DAppNode."
    log ""

    if [[ "$has_wireguard" == "true" ]]; then
        log "--- Wireguard ---"
        docker exec -i DAppNodeCore-api.wireguard.dnp.dappnode.eth getWireguardCredentials "${localhost_flag[@]}" 2>&1 || \
            warn "Wireguard credentials not yet available. Try later with: dappnode_wireguard${localhost_flag:+ ${localhost_flag[*]}}"
    fi

    if [[ "$has_wireguard" == "true" && "$has_vpn" == "true" ]]; then
        log ""
    fi

    if [[ "$has_vpn" == "true" ]]; then
        log "--- OpenVPN ---"
        docker exec -i DAppNodeCore-vpn.dnp.dappnode.eth vpncli get dappnode_admin "${localhost_flag[@]}" 2>&1 || \
            warn "OpenVPN credentials not yet available. Try later with: dappnode_openvpn_get dappnode_admin${localhost_flag:+ ${localhost_flag[*]}}"
    fi

    log ""
    log "Import the configuration above into your VPN client of choice to access your DAppNode at http://my.dappnode"
}

# True on a node that is already running or has run dappnode, false on a new one
is_existing_node() {
    [ -n "$(docker ps -aq -f name=DAppNodeCore-)" ]
}

##################
# OS DETECTION   #
##################
OS_TYPE="$(uname -s)"
IS_MACOS=false
IS_LINUX=false
if [[ "$OS_TYPE" == "Darwin" ]]; then
    IS_MACOS=true
elif [[ "$OS_TYPE" == "Linux" ]]; then
    IS_LINUX=true
else
    die "Unsupported operating system: $OS_TYPE"
fi

#############
# VARIABLES #
#############
# Dirs - macOS uses $HOME/dappnode, Linux uses /usr/src/dappnode
if $IS_MACOS; then
    DAPPNODE_DIR="$HOME/dappnode"
else
    DAPPNODE_DIR="/usr/src/dappnode"
fi
DAPPNODE_CORE_DIR="${DAPPNODE_DIR}/DNCORE"
LOGS_DIR="$DAPPNODE_DIR/logs"
# New files are downloaded and checked here before they replace any other. It cannot be inside DNCORE:
# all the compose files in there are used
STAGING_DIR="${DAPPNODE_DIR}/staging"
# Last version of the files replaced by this script
BACKUP_DIR="${DAPPNODE_DIR}/backup"
# Files
LOGFILE="${LOGS_DIR}/dappnode_install.log"
DAPPNODE_PROFILE="${DAPPNODE_CORE_DIR}/.dappnode_profile"
# Linux-only paths
if $IS_LINUX; then
    MOTD_FILE="/etc/motd"
    UPDATE_MOTD_DIR="/etc/update-motd.d"
fi
# Get URLs
IPFS_ENDPOINT=${IPFS_ENDPOINT:-"https://ipfs-gateway.dappnode.net"}
# PROFILE_URL env is used to fetch the core packages versions that will be used to build the release in script install method
PROFILE_URL=${PROFILE_URL:-"https://github.com/dappnode/DAppNode/releases/latest/download/dappnode_profile.sh"}
DAPPNODE_ACCESS_CREDENTIALS="${DAPPNODE_DIR}/scripts/dappnode_access_credentials.sh"
DAPPNODE_ACCESS_CREDENTIALS_URL="https://github.com/dappnode/DAppNode/releases/latest/download/dappnode_access_credentials.sh"
# Other

# Architecture detection (cross-platform)
if $IS_MACOS; then
    ARCH="$(uname -m)"
    [[ "$ARCH" == "x86_64" ]] && ARCH="amd64"
    # arm64 is already correct for Apple Silicon
else
    ARCH="$(dpkg --print-architecture)"
fi

##############################
# Cross-platform Helpers     #
##############################

# Download a file: download_file <destination> <url>
# The destination is only written if the download is complete
download_file() {
    local dest="$1"
    local url="$2"
    log "Downloading from $url to $dest"
    mkdir -p "$(dirname "$dest")"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL -o "${dest}.part" "$url" || return 1
    else
        wget -q --show-progress --progress=bar:force -O "${dest}.part" "$url" || return 1
    fi
    mv "${dest}.part" "$dest"
}

# Download content to stdout: download_stdout <url>
download_stdout() {
    local url="$1"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$url"
        return
    fi
    wget -q -O- "$url"
}

# Normalize IPFS refs and (if needed) infer the missing :<version> from dappnode_package.json
# Accepts:
#   - /ipfs/<cid>:<version>
#   - /ipfs/<cid>               (version inferred)
#   - ipfs/<cid>[:<version>]    (leading slash normalized)
normalize_ipfs_version_ref() {
    local raw_ref="$1"
    local comp="$2"
    local ref="$raw_ref"

    if [[ "$ref" == ipfs/* ]]; then
        ref="/$ref"
    fi

    # If it already has :<version>, we're done
    if [[ "$ref" == /ipfs/*:* ]]; then
        echo "$ref"
        return 0
    fi

    # If it's an IPFS ref without a :<version>, infer it from the manifest in the CID
    if [[ "$ref" == /ipfs/* ]]; then
        local cid_path="$ref"
        local manifest_url="${IPFS_ENDPOINT%/}${cid_path}/dappnode_package.json"
        local manifest
        # On the first boot after an ISO install this runs from rc.local, which
        # does not wait for DHCP (Debian's allow-hotplug interfaces are not part
        # of network-online.target), so give the network up to ~2 minutes.
        local attempt
        for attempt in $(seq 1 24); do
            manifest="$(download_stdout "$manifest_url" 2>/dev/null || true)"
            [[ -n "$manifest" ]] && break
            # stdout is this function's return value, so report on stderr
            [[ "$attempt" -eq 1 ]] && warn "Could not fetch IPFS manifest for ${comp} yet, retrying..." >&2
            [[ "$attempt" -lt 24 ]] && sleep 5
        done
        if [[ -z "$manifest" ]]; then
            error "Could not fetch IPFS manifest for ${comp} from: $manifest_url" >&2
            error "Provide ${comp}_VERSION as /ipfs/<cid>:<version> (example: /ipfs/Qm...:0.2.11)" >&2
            return 1
        fi

        local inferred_version
        inferred_version="$(
            echo "$manifest" |
                tr -d '\r' |
                grep -m1 '"version"' |
                sed -E 's/.*"version"[[:space:]]*:[[:space:]]*"([^\"]+)".*/\1/'
        )"

        if [[ -z "$inferred_version" || "$inferred_version" == "$manifest" ]]; then
            error "Could not infer version for ${comp} from IPFS manifest: $manifest_url" >&2
            error "Provide ${comp}_VERSION as /ipfs/<cid>:<version>" >&2
            return 1
        fi

        echo "${cid_path}:${inferred_version}"
        return 0
    fi

    # Not an IPFS ref; return as-is
    echo "$raw_ref"
}

# Cross-platform in-place sed (macOS requires '' after -i)
sed_inplace() {
    if $IS_MACOS; then
        sed -i '' "$@"
    else
        sed -i "$@"
    fi
}

##############################
# Compose Patching Helpers   #
##############################

# Remove journald logging from compose files (not supported on macOS Docker Desktop)
remove_logging_section() {
    local file="$1"
    sed_inplace '/logging/d;/journald/d' "$file"
}

# Replace Linux paths with macOS paths in compose files
patch_compose_paths() {
    local file="$1"
    sed_inplace "s|/usr/src/dappnode|${DAPPNODE_DIR}|g" "$file"
}

# Patch dappmanager compose for macOS: inject env vars the container needs
# to know the host core-dir path and to skip host-only operations,
# and fix the DNCORE volume mount to use the macOS host path.
patch_dappmanager_compose_for_macos() {
    local file="$1"

    # Replace the host side of the DNCORE volume mount with the actual DAPPNODE_CORE_DIR value
    # e.g. /usr/src/dappnode/DNCORE/:/usr/src/app/DNCORE/ -> $HOME/dappnode/DNCORE/:/usr/src/app/DNCORE/
    sed_inplace "s|[^[:space:]]*:/usr/src/app/DNCORE/|${DAPPNODE_CORE_DIR}/:/usr/src/app/DNCORE/|" "$file"

    local envs_to_add=()

    # DAPPNODE_CORE_DIR: lets the container know the host's DNCORE path
    if ! grep -q "DAPPNODE_CORE_DIR" "$file"; then
        envs_to_add+=("      - DAPPNODE_CORE_DIR=${DAPPNODE_CORE_DIR}")
    fi

    # DISABLE_HOST_SCRIPTS: tells the container to skip host-only scripts
    if ! grep -q "DISABLE_HOST_SCRIPTS" "$file"; then
        envs_to_add+=("      - DISABLE_HOST_SCRIPTS=${DISABLE_HOST_SCRIPTS}")
    fi

    [[ ${#envs_to_add[@]} -gt 0 ]] || return 0

    local tmp="${file}.tmp"
    local insert_file="${file}.envinsert"

    # macOS ships BSD awk, which can error with "newline in string" if a -v argument contains
    # literal newlines. Write the insertion block to a temp file and have awk read it.
    printf '%s\n' "${envs_to_add[@]}" >"$insert_file"

    awk -v insfile="$insert_file" '
        /^[[:space:]]*environment:[[:space:]]*$/ {
            print
            while ((getline line < insfile) > 0) print line
            close(insfile)
            next
        }
        { print }
    ' "$file" >"$tmp" && mv "$tmp" "$file"

    rm -f "$insert_file" || true
}

bootstrap_filesystem() {
    if [[ "${UPDATE}" == "true" ]]; then
        rm -f "${LOGFILE}" || true
    fi

    # Create necessary directories
    mkdir -p "${DAPPNODE_DIR}"
    mkdir -p "${DAPPNODE_CORE_DIR}"
    mkdir -p "${DAPPNODE_DIR}/scripts"
    mkdir -p "${DAPPNODE_CORE_DIR}/scripts"
    mkdir -p "${DAPPNODE_DIR}/config"
    mkdir -p "${LOGS_DIR}"
    mkdir -p "${BACKUP_DIR}"
    mkdir -p "${STAGING_DIR}"
    # The compose files can have passwords
    chmod 700 "${BACKUP_DIR}" "${STAGING_DIR}"

    # Ensure the log file path exists before first use by helpers.
    touch "${LOGFILE}" || true
}

# Two installations at the same time would use the same staging files
lock_installation() {
    # Not available on macOS
    command -v flock >/dev/null 2>&1 || return 0
    exec 9>"${STAGING_DIR}/lock"
    flock -n 9 || die "Another installation is running"
}

# Of an interrupted installation only the images are used again, the other files are small
clean_staging() {
    rm -f "${STAGING_DIR:?}"/docker-compose-*.yml* "${STAGING_DIR:?}"/dappnode_package-*.json "${STAGING_DIR:?}/.dappnode_profile"
}

# Generic helper: returns 0 if a process is bound to the given port, 1 if not.
# Usage: is_port_listening <port> [tcp|udp]
#   tcp (default): matches TCP sockets in LISTEN state
#   udp: matches any process bound to the UDP port
is_port_listening() {
    local port="$1"
    local proto="${2:-tcp}"
    if [[ "$proto" == "udp" ]]; then
        lsof -i "udp:${port}" -P -n 2>/dev/null | grep -q .
    else
        lsof -i "tcp:${port}" -P -n 2>/dev/null | grep -q "(LISTEN)"
    fi
}

# Check if ports 80/443 are occupied. Sets HTTPS_PORTS_BLOCKED=true/false.
check_https_ports_conflict() {
    if ! command -v lsof >/dev/null 2>&1; then
        warn "lsof not found; assuming ports 80/443 are in use (HTTPS will be skipped)"
        HTTPS_PORTS_BLOCKED=true
        return
    fi

    if ! is_port_listening 80 && ! is_port_listening 443; then
        HTTPS_PORTS_BLOCKED=false
        return
    fi

    HTTPS_PORTS_BLOCKED=true
}

# Check that ports required by VPN/Wireguard are not already in use by another process.
# Must be called after PKGS is populated. Exits with a helpful error on conflict.
check_vpn_ports_conflict() {
    if ! command -v lsof >/dev/null 2>&1; then
        return  # cannot check; proceed and let the container report a bind error
    fi

    # A conflict must not stop the repair of the other packages: it is reported when the package does not start
    if is_existing_node; then
        return
    fi

    local pkg
    for pkg in "${PKGS[@]}"; do
        case "$pkg" in
            WIREGUARD)
                if is_port_listening 51820 udp; then
                    error "Port 51820/UDP is already in use on this host."
                    error "This port is required by the Wireguard package and must be free before installing."
                    error "Free up port 51820 and re-run the installer, or — if you do not need VPN"
                    error "connectivity — consider using --minimal instead (advanced users only)."
                    exit 1
                fi
                ;;
            VPN)
                local vpn_blocked=()
                is_port_listening 1194 udp && vpn_blocked+=(1194/UDP)
                is_port_listening 8092 tcp && vpn_blocked+=(8092/TCP)
                if [[ ${#vpn_blocked[@]} -gt 0 ]]; then
                    error "Port(s) ${vpn_blocked[*]} are already in use on this host."
                    error "These ports are required by the OpenVPN package and must be free before installing."
                    error "Free up the port(s) and re-run the installer, or — if you do not need VPN"
                    error "connectivity — consider using --minimal instead (advanced users only)."
                    exit 1
                fi
                ;;
        esac
    done
}

# Determine packages to be installed
determine_packages() {
    # Explicit package list override from flag/env always has top priority.
    # It supersedes MINIMAL/LITE and any OS/port-based package determination.
    if [[ -n "${PACKAGES//[[:space:],]/}" ]]; then
        local raw token normalized
        local custom_pkgs=()

        raw="${PACKAGES//,/ }"
        for token in $raw; do
            normalized="$(echo "$token" | tr '[:lower:]' '[:upper:]')"
            case "$normalized" in
                HTTPS|BIND|IPFS|VPN|WIREGUARD|DAPPMANAGER|WIFI|NOTIFICATIONS|PREMIUM)
                    ;;
                *)
                    die "Unknown package in --packages/PACKAGES: '$token'. Allowed: HTTPS,BIND,IPFS,VPN,WIREGUARD,DAPPMANAGER,WIFI,NOTIFICATIONS,PREMIUM"
                    ;;
            esac

            local exists=false
            local pkg
            for pkg in "${custom_pkgs[@]}"; do
                if [[ "$pkg" == "$normalized" ]]; then
                    exists=true
                    break
                fi
            done

            if [[ "$exists" == "false" ]]; then
                custom_pkgs+=("$normalized")
            fi
        done

        [[ ${#custom_pkgs[@]} -gt 0 ]] || die "--packages/PACKAGES was provided but no valid packages were found"

        # DAPPMANAGER is required for a functional install; ensure it's present on explicit overrides.
        local has_dappmanager=false
        local pkg
        for pkg in "${custom_pkgs[@]}"; do
            if [[ "$pkg" == "DAPPMANAGER" ]]; then
                has_dappmanager=true
                break
            fi
        done
        if [[ "$has_dappmanager" == "false" ]]; then
            custom_pkgs+=("DAPPMANAGER")
            log "--packages/PACKAGES did not include DAPPMANAGER; appending it automatically"
        fi

        if [[ "${MINIMAL}" == "true" || "${LITE}" == "true" ]]; then
            log "Custom packages provided; overriding --minimal/--lite and MINIMAL/LITE"
        fi
        MINIMAL=false
        LITE=false
        PKGS=("${custom_pkgs[@]}")

        log "Packages override enabled via --packages/PACKAGES"
        log "Packages to be installed: ${PKGS[*]}"
        log "PKGS: ${PKGS[*]}"
        for comp in "${PKGS[@]}"; do
            local ver_var
            ver_var="${comp}_VERSION"
            log "$ver_var = ${!ver_var-}"
        done
        return 0
    fi

    # Global override: new minimal install, regardless of OS.
    if [[ "${MINIMAL}" == "true" ]]; then
        PKGS=(BIND DAPPMANAGER NOTIFICATIONS PREMIUM)
        log "Minimal mode enabled; overriding packages"
        log "Packages to be installed: ${PKGS[*]}"
        log "PKGS: ${PKGS[*]}"
        for comp in "${PKGS[@]}"; do
            local ver_var
            ver_var="${comp}_VERSION"
            log "$ver_var = ${!ver_var-}"
        done
        return 0
    fi

    # Global override: lite install (former minimal behavior), regardless of OS.
    if [[ "${LITE}" == "true" ]]; then
        PKGS=(BIND VPN WIREGUARD DAPPMANAGER NOTIFICATIONS PREMIUM)
        log "Lite mode enabled; overriding packages"
        log "Packages to be installed: ${PKGS[*]}"
        log "PKGS: ${PKGS[*]}"
        for comp in "${PKGS[@]}"; do
            local ver_var
            ver_var="${comp}_VERSION"
            log "$ver_var = ${!ver_var-}"
        done
        return 0
    fi

    # Default mode (no --packages/--minimal/--lite) on an existing node: nothing new to install.
    # add_installed_packages adds the rest of its packages.
    if is_existing_node; then
        PKGS=(DAPPMANAGER)
        return 0
    fi

    # Default mode (no --packages/--minimal/--lite): install full package set.
    # HTTPS is included only when ports 80/443 are available.
    check_https_ports_conflict
    if [ "$HTTPS_PORTS_BLOCKED" == "true" ]; then
        PKGS=(BIND IPFS VPN WIREGUARD DAPPMANAGER WIFI NOTIFICATIONS PREMIUM)
    else
        PKGS=(HTTPS BIND IPFS VPN WIREGUARD DAPPMANAGER WIFI NOTIFICATIONS PREMIUM)
    fi

    log "Packages to be installed: ${PKGS[*]}"

    # Debug: print all PKGS and their version variables
    log "PKGS: ${PKGS[*]}"
    for comp in "${PKGS[@]}"; do
        local ver_var
        ver_var="${comp}_VERSION"
        log "$ver_var = ${!ver_var-}"
    done
}

# Print the name of a package without ".dnp.dappnode.eth": NEXUS_PROOFS -> nexus-proofs
package_name() {
    echo "$1" | tr '[:upper:]_' '[:lower:]-'
}

# Print the containers of a core package, in any state. An interrupted docker compose leaves
# them with a prefix: <id>_DAppNodeCore-...
containers_of() {
    local name
    name="$(package_name "$1")"
    docker ps -a --format '{{.Names}}' | grep -E "^([0-9a-f]+_)?DAppNodeCore-([a-z0-9-]+\.)?${name}\.dnp\.dappnode\.eth$" || true
}

# Add to PKGS the packages of this node that were not asked for, to repair them if needed
add_installed_packages() {
    local comp yml_file
    for comp in BIND IPFS VPN WIREGUARD HTTPS WIFI NOTIFICATIONS PREMIUM CORE NEXUS_PROOFS; do
        [[ " ${PKGS[*]} " != *" ${comp} "* ]] || continue
        if is_pending "$comp"; then
            PKGS+=("$comp")
            continue
        fi
        yml_file="${DAPPNODE_CORE_DIR}/docker-compose-$(package_name "$comp").yml"
        case "$comp" in
            BIND)
                # Without its container it still has to be started
                [ -f "$yml_file" ] || [ -n "$(containers_of "$comp")" ] || continue
                ;;
            CORE|NEXUS_PROOFS)
                # Not installed by this script. Older versions of it deleted their compose files
                [ ! -f "$yml_file" ] && [ -n "$(containers_of "$comp")" ] || continue
                ;;
            *)
                # The compose file stays when a package is removed, only the container tells that it is installed
                [ -n "$(containers_of "$comp")" ] || continue
                ;;
        esac
        PKGS+=("$comp")
    done
    log "Packages of this node: ${PKGS[*]}"
}

# True if version $1 is newer than $2
is_newer() {
    [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$1" ]
}

# Print the version of an installed package, from its compose file or else from its container
installed_version() {
    local comp="$1" yml_file="$2"
    local container version=""
    if valid_compose "$yml_file"; then
        version="$(version_of "$yml_file")"
    fi
    if [ -z "$version" ]; then
        container="$(containers_of "$comp" | sed -n 1p)"
        [ -z "$container" ] || version="$(docker inspect -f '{{.Config.Image}}' "$container" | sed -nE 's/^.*:([0-9]+\.[0-9]+\.[0-9]+)$/\1/p')"
    fi
    echo "$version"
}

# Set <comp>_VERSION to the reference to download the given version of a package.
# It fails if there is none: NOTIFICATIONS and PREMIUM are not public on GitHub, only the pinned version can be downloaded
use_version() {
    local comp="$1" version="$2"
    local ver="${comp}_VERSION"
    case "$comp" in
        NOTIFICATIONS|PREMIUM)
            local ref
            ref="$(normalize_ipfs_version_ref "${!ver-}" "$comp")" || return 1
            [[ "${ref##*:}" == "$version" ]] || return 1
            printf -v "$ver" '%s' "$ref"
            ;;
        *)
            printf -v "$ver" '%s' "$version"
            ;;
    esac
}

# Decide what to do with a package. Sets <comp>_ACTION, and <comp>_VERSION to the version to download:
# - install: it is not installed
# - update:  replace it with a newer version, with the same settings
# - restore: its compose file is missing or not valid, get the one of the installed version
# - keep:    it is installed, no file is changed
# - skip:    it cannot be repaired
decide_action() {
    local comp="$1"
    local ver="${comp}_VERSION" action="${comp}_ACTION"
    local name yml_file manifest_file containers installed ref
    name="$(package_name "$comp")"
    yml_file="${DAPPNODE_CORE_DIR}/docker-compose-${name}.yml"
    manifest_file="${DAPPNODE_CORE_DIR}/dappnode_package-${name}.json"
    containers="$(containers_of "$comp")"
    installed="$(installed_version "$comp" "$yml_file")"

    if [ -z "$containers" ] && ! valid_compose "$yml_file"; then
        printf -v "$action" install
        # The manifest is still there if only the compose file was lost
        installed="$(sed -nE 's/^[[:space:]]*"version":[[:space:]]*"([0-9]+\.[0-9]+\.[0-9]+)".*/\1/p' "$manifest_file" 2>/dev/null | sed -n 1p || true)"
        if [ -n "$installed" ] && [[ "${!ver-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && is_newer "$installed" "${!ver}"; then
            log "${comp} ${installed} was installed, newer than ${!ver}"
            printf -v "$ver" '%s' "$installed"
        fi
        return 0
    fi

    if [[ "$comp" == "DAPPMANAGER" && "${UPDATE}" == "true" && -n "$containers" && -n "$installed" && "${!ver-}" != dev:* ]]; then
        ref="$(normalize_ipfs_version_ref "${!ver-}" "$comp")" || exit 1
        if is_newer "${ref##*:}" "$installed"; then
            log "${comp} will be updated from ${installed} to ${ref##*:}"
            printf -v "$ver" '%s' "$ref"
            printf -v "$action" update
            return 0
        fi
        log "${comp} ${installed} is not older than ${ref##*:}. Not updated"
    fi

    if valid_compose "$yml_file"; then
        printf -v "$action" keep
        log "${comp} ${installed:-(development version)} is installed. Not changed"
        # The version is only used to download the images or the manifest, if they are missing
        if { images_loaded "$yml_file" && [ -f "$manifest_file" ]; } || ! use_version "$comp" "$installed"; then
            printf -v "$ver" '%s' "$installed"
        fi
    elif [ -n "$installed" ] && use_version "$comp" "$installed"; then
        printf -v "$action" restore
        warn "The compose file of ${comp} ${installed} is missing or not valid. It will be restored with the same environment. Ports and volumes that were changed must be set again"
    else
        printf -v "$action" skip
        printf -v "$ver" '%s' "$installed"
        warn "The compose file of ${comp} ${installed:-(development version)} is missing or not valid and cannot be restored. Install it again from the UI"
        FAILED_PKGS+=("${comp} has no valid compose file. Install it again from the UI")
    fi
}

valid_ip() {
    local ip="$1"
    if [[ ! "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        return 1
    fi

    local IFS='.'
    # shellcheck disable=SC2206
    local octets=( $ip )
    [[ ${#octets[@]} -eq 4 ]] || return 1
    [[ ${octets[0]} -le 255 && ${octets[1]} -le 255 && ${octets[2]} -le 255 && ${octets[3]} -le 255 ]]
}

configure_static_ip() {
    if [[ -z "${STATIC_IP}" ]]; then
        return 0
    fi

    if valid_ip "$STATIC_IP"; then
        echo "$STATIC_IP" >"${DAPPNODE_DIR}/config/static_ip"
    else
        die "The static IP provided (${STATIC_IP}) is not valid."
    fi
}

ensure_profile_loaded() {
    # A new profile replaces the current one with the rest of the files, in dappnode_core_place
    local profile="${STAGING_DIR}/.dappnode_profile"

    # If LOCAL_PROFILE_PATH is set, use it as the profile source instead of downloading
    if [[ -n "${LOCAL_PROFILE_PATH}" ]]; then
        log "Using local profile: ${LOCAL_PROFILE_PATH}"
        cp "$LOCAL_PROFILE_PATH" "$profile"
    elif [[ "${UPDATE}" == "true" || ! -f "$DAPPNODE_PROFILE" ]]; then
        download_file "$profile" "${PROFILE_URL}" || die "Could not download the profile from ${PROFILE_URL}"
    else
        profile="$DAPPNODE_PROFILE"
    fi

    { bash -n "$profile" && grep -q "DAPPMANAGER_VERSION=" "$profile"; } || die "Not a valid profile: ${profile}"

    # shellcheck disable=SC1090
    source "$profile"
}

resolve_packages() {
    # The indirect variable expansion used in ${!ver##*:} allows us to use versions like 'dev:development'
    # If such variable with 'dev:'' suffix is used, then the component is built from specified branch or commit.
    # you can also specify an IPFS version like /ipfs/<cid>:<version> (the exact version is required).
    determine_packages
    ! is_existing_node || add_installed_packages
    check_vpn_ports_conflict
    for comp in "${PKGS[@]}"; do
        ver="${comp}_VERSION"
        decide_action "$comp"
        if needs_start "$comp"; then printf -v "${comp}_START" true; else printf -v "${comp}_START" false; fi
        log "Processing $comp: ${!ver-}"

        raw_version_ref="${!ver-}"
        if [[ "$raw_version_ref" == /ipfs/* || "$raw_version_ref" == ipfs/* ]]; then
            resolved_ref="$(normalize_ipfs_version_ref "$raw_version_ref" "$comp")" || exit 1
            printf -v "${comp}_VERSION" '%s' "$resolved_ref"
            raw_version_ref="$resolved_ref"
            log "Using IPFS for ${comp}: ${raw_version_ref%:*} (version ${raw_version_ref##*:})"
            DOWNLOAD_URL="${IPFS_ENDPOINT%/}${raw_version_ref%:*}"
            version_for_filenames="${raw_version_ref##*:}"
        else
            version_for_filenames="${raw_version_ref##*:}"
            DOWNLOAD_URL="https://github.com/dappnode/DNP_${comp}/releases/download/v${version_for_filenames}"
        fi
        comp_lower="$(package_name "$comp")"
        printf -v "${comp}_URL" '%s' "${DOWNLOAD_URL}/${comp_lower}.dnp.dappnode.eth_${version_for_filenames}_linux-${ARCH}.txz"
        printf -v "${comp}_YML" '%s' "${DOWNLOAD_URL}/docker-compose.yml"
        printf -v "${comp}_MANIFEST" '%s' "${DOWNLOAD_URL}/dappnode_package.json"
        printf -v "${comp}_YML_FILE" '%s' "${DAPPNODE_CORE_DIR}/docker-compose-${comp_lower}.yml"
        printf -v "${comp}_FILE" '%s' "${DAPPNODE_CORE_DIR}/${comp_lower}.dnp.dappnode.eth_${version_for_filenames}_linux-${ARCH}.txz"
        printf -v "${comp}_MANIFEST_FILE" '%s' "${DAPPNODE_CORE_DIR}/dappnode_package-${comp_lower}.json"
    done
}

dappnode_core_build() {
    for comp in "${PKGS[@]}"; do
        ver="${comp}_VERSION"
        if [[ ${!ver} == dev:* ]]; then
            if $IS_MACOS; then
                error "Development builds (dev:*) are not supported on macOS."
                exit 1
            fi
            log "Cloning & building DNP_${comp}..."
            if ! dpkg -s git >/dev/null 2>&1; then
                apt-get install -y git
            fi
            local tmpdir
            tmpdir="$(mktemp -d)"
            pushd "$tmpdir" >/dev/null || {
                error "Error on pushd"
                exit 1
            }
            git clone -b "${!ver##*:}" https://github.com/dappnode/DNP_"${comp}"
            # Change version in YAML to the custom one
            local docker_ver comp_lower
            docker_ver="$(echo "${!ver##*:}" | sed 's/\//_/g')"
            comp_lower="$(echo "$comp" | tr '[:upper:]' '[:lower:]')"
            sed_inplace "s~^\(\s*image\s*:\s*\).*~\1${comp_lower}.dnp.dappnode.eth:${docker_ver}~" "DNP_${comp}/docker-compose.yml"
            docker compose -f ./DNP_"${comp}"/docker-compose.yml build
            cp "./DNP_${comp}/docker-compose.yml" "${STAGING_DIR}/docker-compose-${comp_lower}.yml"
            cp "./DNP_${comp}/dappnode_package.json" "${STAGING_DIR}/dappnode_package-${comp_lower}.json"
            rm -rf "./DNP_${comp}"
            popd >/dev/null || {
                error "Error on popd"
                exit 1
            }
            rm -rf "$tmpdir"
        fi
    done
}

# True if a compose file exists and docker compose can use it
valid_compose() {
    [ -f "$1" ] && docker compose -f "$1" config -q >/dev/null 2>&1
}

# Print the images of a compose file, one per line
images_of() {
    sed -nE "s/^[[:space:]]*image:[[:space:]]*[\"']?([^\"'[:space:]]+)[\"']?[[:space:]]*\$/\1/p" "$1"
}

# Print the version x.y.z of the package of a compose file, or nothing if it has another format
version_of() {
    images_of "$1" | sed -nE 's/^[a-z0-9.-]+\.dnp\.dappnode\.eth:([0-9]+\.[0-9]+\.[0-9]+)$/\1/p' | sed -n 1p
}

# True if docker has all the images of a compose file
images_loaded() {
    local image
    for image in $(images_of "$1"); do
        docker image inspect "$image" >/dev/null 2>&1 || return 1
    done
}

valid_image_file() {
    [ -s "$1" ] || return 1
    # Not available by default on macOS
    command -v xz >/dev/null 2>&1 || return 0
    xz -t "$1" 2>/dev/null
}

# Download the manifest of a package to the staging dir, and check it
stage_manifest() {
    local comp="$1"
    local ver="${comp}_VERSION" manifest_var="${comp}_MANIFEST" manifest_file_var="${comp}_MANIFEST_FILE"
    local manifest_file version
    manifest_file="${STAGING_DIR}/$(basename "${!manifest_file_var}")"
    version="${!ver##*:}"

    log "Downloading ${comp} manifest..."
    download_file "$manifest_file" "${!manifest_var}" || return 1
    if ! grep -q "\"version\"[[:space:]]*:[[:space:]]*\"${version}\"" "$manifest_file"; then
        error "The manifest of ${comp} is not valid or is not of version ${version}: ${!manifest_var}"
        rm -f "$manifest_file"
        return 1
    fi
}

# Download the compose file of a package to the staging dir, and check it
stage_compose() {
    local comp="$1"
    local ver="${comp}_VERSION" yml_var="${comp}_YML" yml_file_var="${comp}_YML_FILE"
    local yml_file version
    yml_file="${STAGING_DIR}/$(basename "${!yml_file_var}")"
    version="${!ver##*:}"

    log "Downloading ${comp} yml..."
    download_file "$yml_file" "${!yml_var}" || return 1

    # macOS: patch compose files for Docker Desktop compatibility
    if $IS_MACOS; then
        remove_logging_section "$yml_file"
        patch_compose_paths "$yml_file"
        # Inject macOS-specific env vars into the dappmanager compose
        if [[ "$comp" == "DAPPMANAGER" ]]; then
            patch_dappmanager_compose_for_macos "$yml_file"
        fi
    fi

    if ! valid_compose "$yml_file" || [[ "$(version_of "$yml_file")" != "$version" ]]; then
        error "The compose file of ${comp} is not valid or is not of version ${version}: ${!yml_var}"
        rm -f "$yml_file"
        return 1
    fi

    local action="${comp}_ACTION"
    if [[ "${!action}" == "update" || "${!action}" == "restore" ]]; then
        keep_settings "$comp" "$yml_file" "${!yml_file_var}" || { rm -f "$yml_file"; return 1; }
    fi
}

# Copy the settings of an installed package to its new compose file: keep_settings <comp> <new> <current>
keep_settings() {
    local comp="$1" new="$2" current="$3"
    local env_file="${new}.env" tmp="${new}.tmp"
    local container

    for container in $(containers_of "$comp"); do
        docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$container" || return 1
    done >"$env_file"

    # Each variable of the compose file, "- KEY=value" or "- KEY", takes the value that the container has
    awk -v envfile="$env_file" '
        BEGIN {
            while ((getline line < envfile) > 0) {
                i = index(line, "=")
                if (i > 1) old[substr(line, 1, i - 1)] = substr(line, i + 1)
            }
        }
        match($0, /^ *- [A-Z_][A-Z0-9_]*(=|$)/) {
            split($0, parts, "- ")
            key = parts[2]
            sub(/=.*/, "", key)
            if (key in old) {
                # One character at a time: gsub reads backslashes in the replacement differently in each awk
                value = ""
                for (i = 1; i <= length(old[key]); i++) {
                    c = substr(old[key], i, 1)
                    if (c == "\\" || c == "\"") c = "\\" c
                    if (c == "$") c = "$$"
                    value = value c
                }
                printf "%s- \"%s=%s\"\n", parts[1], key, value
                next
            }
        }
        { print }
    ' "$new" >"$tmp" && mv "$tmp" "$new" || return 1
    rm -f "$env_file"

    # The dappmanager has no ports of its own, but the user can add them
    if [[ "$comp" == "DAPPMANAGER" ]] && valid_compose "$current" && ! grep -q "^    ports:" "$new"; then
        awk '
            FNR == NR {
                if (/^    ports:/) in_ports = 1
                else if (!/^      /) in_ports = 0
                if (in_ports) ports = ports $0 "\n"
                next
            }
            { print }
            /^    container_name:/ { printf "%s", ports }
        ' "$current" "$new" >"$tmp" && mv "$tmp" "$new" || return 1
    fi

    if ! valid_compose "$new"; then
        error "Could not keep the settings of ${comp}"
        return 1
    fi
}

# Set <comp>_FILE to a complete image file of a package, downloaded if there is none
stage_image() {
    local comp="$1"
    local file_var="${comp}_FILE" url_var="${comp}_URL"
    local file

    # The ISO brings the images in DNCORE. An interrupted installation leaves them in the staging dir
    for file in "${STAGING_DIR}/$(basename "${!file_var}")" "${!file_var}"; do
        if valid_image_file "$file"; then
            log "Using ${file}"
            printf -v "$file_var" '%s' "$file"
            return 0
        fi
    done

    log "Downloading ${comp} tar..."
    file="${STAGING_DIR}/$(basename "${!file_var}")"
    download_file "$file" "${!url_var}" || return 1
    if ! valid_image_file "$file"; then
        error "The image file of ${comp} is not valid: ${!url_var}"
        return 1
    fi
    printf -v "$file_var" '%s' "$file"
}

# Print the compose file that a package will have after the installation
next_compose() {
    local yml_file_var="$1_YML_FILE"
    local staged
    staged="${STAGING_DIR}/$(basename "${!yml_file_var}")"
    if [ -f "$staged" ]; then echo "$staged"; else echo "${!yml_file_var}"; fi
}

# Download and check everything that is missing. Nothing in use is changed
dappnode_core_download() {
    for comp in "${PKGS[@]}"; do
        ver="${comp}_VERSION"
        local action="${comp}_ACTION" start="${comp}_START"
        if [[ ${!ver} != dev:* && "${!action}" != "skip" ]]; then
            local manifest_file_var="${comp}_MANIFEST_FILE"

            if [[ "${!action}" == "keep" ]]; then
                [ -f "${!manifest_file_var}" ] || stage_manifest "$comp" || warn "Could not restore the manifest of ${comp}"
            elif ! stage_manifest "$comp" || ! stage_compose "$comp"; then
                case "${!action}:${comp}" in
                    restore:BIND|restore:DAPPMANAGER|install:*|update:*)
                        die "Could not download ${comp}. No package was changed"
                        ;;
                esac
                # It keeps running as it is, do not stop the repair of the rest
                warn "Could not restore the compose file of ${comp}"
                FAILED_PKGS+=("${comp} has no valid compose file, and it could not be downloaded")
                printf -v "$action" skip
                continue
            fi
            if [[ "${!start}" == "true" ]] && ! images_loaded "$(next_compose "$comp")"; then
                stage_image "$comp" || die "Could not download ${comp}. No package was changed"
            fi
        fi
    done
}

dappnode_core_load() {
    for comp in "${PKGS[@]}"; do
        ver="${comp}_VERSION"
        local file_var="${comp}_FILE" action="${comp}_ACTION" start="${comp}_START"
        [[ "${!action}" != "skip" && "${!start}" == "true" ]] || continue
        if [[ ${!ver} != dev:* ]] && ! images_loaded "$(next_compose "$comp")"; then
            docker load -i "${!file_var}" 2>&1 | tee -a "$LOGFILE"
        fi
    done
}

# Move the checked files to their place, each one in a single step. If this is interrupted
# all the files are still valid, and the next run does the rest
dappnode_core_place() {
    local action start yml_file_var manifest_file_var file staged

    for comp in "${PKGS[@]}"; do
        start="${comp}_START"
        [[ "${!start}" != "true" ]] || echo "$comp"
    done >"$PENDING_FILE"

    for comp in "${PKGS[@]}"; do
        action="${comp}_ACTION"
        [[ "${!action}" != "skip" ]] || continue
        yml_file_var="${comp}_YML_FILE"
        manifest_file_var="${comp}_MANIFEST_FILE"
        # The compose file goes last, it is the one that says what is installed
        for file in "${!manifest_file_var}" "${!yml_file_var}"; do
            staged="${STAGING_DIR}/$(basename "$file")"
            [ -f "$staged" ] || continue
            [ ! -f "$file" ] || cp -p "$file" "$BACKUP_DIR/"
            mv "$staged" "$file"
        done
    done

    if [ -f "${STAGING_DIR}/.dappnode_profile" ]; then
        mv "${STAGING_DIR}/.dappnode_profile" "$DAPPNODE_PROFILE"
    fi

    # Already loaded into docker
    rm -f "${STAGING_DIR:?}"/*.txz* "${DAPPNODE_CORE_DIR:?}"/*.txz*
}

customMotd() {
    generateMotdText

    if [ -d "${UPDATE_MOTD_DIR}" ]; then
        # Ubuntu configuration
        modifyMotdGeneration
    fi
}

# Debian distros use /etc/motd plain text file
generateMotdText() {
    local welcome_message

    # Check and create the MOTD file if it does not exist
    if [ ! -f "${MOTD_FILE}" ]; then
        touch "${MOTD_FILE}"
    fi

    # Write the ASCII art and welcome message as plain text
    cat <<'EOF' >"${MOTD_FILE}"
  ___                              _     
 |   \ __ _ _ __ _ __ _ _  ___  __| |___ 
 | |) / _` | '_ \ '_ \ ' \/ _ \/ _` / -_)
 |___/\__,_| .__/ .__/_||_\___/\__,_\___|
           |_|  |_|                      
EOF
    welcome_message="\nChoose a way to connect to your DAppNode, then go to http://my.dappnode\n\n- Wifi\t\tScan and connect to DAppNodeWIFI. Get wifi credentials with dappnode_wifi\n\n- Local Proxy\tConnect to the same router as your DAppNode. Then go to http://dappnode.local\n\n- Wireguard\tDownload Wireguard app on your device. Get your dappnode wireguard credentials with dappnode_wireguard\n\n- Open VPN\tDownload Open VPN app on your device. Get your openVPN creds with dappnode_openvpn\n\n\nTo see a full list of commands available execute dappnode_help\n"
    printf "%b" "$welcome_message" >>"${MOTD_FILE}"
}

# Ubuntu distros use /etc/update-motd.d/ to generate the motd
modifyMotdGeneration() {
    local disabled_motd_dir
    disabled_motd_dir="${UPDATE_MOTD_DIR}/disabled"

    mkdir -p "${disabled_motd_dir}"

    # Move all the files in /etc/update-motd.d/ to /etc/update-motd.d/disabled/
    # Except for the files listed in "files_to_keep"
    files_to_keep="00-header 50-landscape-sysinfo 98-reboot-required"
    local file base_file
    for file in "${UPDATE_MOTD_DIR}"/*; do
        base_file="$(basename "${file}")"
        if [ -f "${file}" ] && ! echo "${files_to_keep}" | grep -qw "${base_file}"; then
            mv "${file}" "${disabled_motd_dir}/"
        fi
    done
}

addSwap() {
    # Is swap enabled?
    IS_SWAP=$(swapon --show | wc -l)

    # if not then create it
    if [ "$IS_SWAP" -eq 0 ]; then
        log 'Swap not found. Adding swapfile.'
        #RAM=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
        #SWAP=$(($RAM * 2))
        SWAP=8388608
        # Leave free space for the packages
        if [ "$(df -Pk / | awk 'NR == 2 {print $4}')" -lt "$((SWAP + 12582912))" ]; then
            warn "Less than 20 GB of free disk space. Swapfile not added."
        elif fallocate -l "${SWAP}k" /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile; then
            # A swapfile that does not work must never be in fstab
            grep -q '^/swapfile[[:space:]]' /etc/fstab || echo '/swapfile none swap defaults 0 0' >>/etc/fstab
        else
            rm -f /swapfile
            warn "Could not add the swapfile. Continuing without swap."
        fi
    else
        log 'Swap found. No changes made.'
    fi
}

# Add .dappnode_profile sourcing to the user's default shell configuration
add_profile_to_shell() {
    local user_home
    local shell_configs

    if $IS_MACOS; then
        user_home="$HOME"
        # macOS defaults to zsh, but some users still run bash.
        shell_configs=(".zshrc" ".zprofile" ".bashrc" ".bash_profile")
    else
        # Linux: determine user home from /etc/passwd
        local user_name
        user_name=$(awk -F: '$3==1000 {print $1; exit}' /etc/passwd || true)
        if [ -n "$user_name" ]; then
            user_home="/home/$user_name"
        else
            user_home="/root"
        fi
        shell_configs=(".profile" ".bashrc")
    fi

    for config_file in "${shell_configs[@]}"; do
        local config_path="${user_home}/${config_file}"
        local source_line

        # .profile may be evaluated by /bin/sh (dash on Debian/Ubuntu) where `source` is not valid.
        # Use POSIX '.' there; use `source` elsewhere (bash/zsh).
        if [ "$config_file" = ".profile" ]; then
            source_line="[ -f \"${DAPPNODE_PROFILE}\" ] && . \"${DAPPNODE_PROFILE}\""
        else
            source_line="[ -f \"${DAPPNODE_PROFILE}\" ] && source \"${DAPPNODE_PROFILE}\""
        fi

        # Create config file if it doesn't exist
        [ ! -f "$config_path" ] && touch "$config_path"
        # Add profile sourcing if not already present
        if ! grep -q "${DAPPNODE_PROFILE}" "$config_path"; then
            echo "########          DAPPNODE PROFILE          ########" >> "$config_path"
            echo "$source_line" >> "$config_path"
            echo "" >> "$config_path"
        fi
    done
}

# True if all the containers of a package are running
is_running() {
    local containers
    containers="$(containers_of "$1")"
    # shellcheck disable=SC2086
    [ -n "$containers" ] && [ -z "$(docker inspect -f '{{.State.Status}}' $containers | grep -vx running || true)" ]
}

# Packages that an interrupted or failed installation has yet to start, one per line
PENDING_FILE="${STAGING_DIR}/pending"

is_pending() {
    grep -qx "$1" "$PENDING_FILE" 2>/dev/null
}

# True if this script has to start a package. On an existing node those that have a container and did not change
# are left as they are, running or stopped, except the two that dappnode cannot work without
needs_start() {
    local comp="$1" action="$1_ACTION"
    [[ "${!action}" != "install" && "${!action}" != "update" ]] || return 0
    is_existing_node || return 0
    [ -n "$(containers_of "$comp")" ] || return 0
    ! is_pending "$comp" || return 0
    [[ "$comp" == "BIND" || "$comp" == "DAPPMANAGER" ]] && ! is_running "$comp"
}

# Packages that need the attention of the user, and why
FAILED_PKGS=()

start_package() {
    local comp="$1" yml_file_var="$1_YML_FILE"
    local recreate=""

    # The container can be the problem, for example if its network was removed and created again
    if [ -n "$(containers_of "$comp")" ] && ! is_running "$comp"; then
        recreate=true
    fi

    log "Starting ${comp}..."
    # Each package is started on its own: the others are not orphans
    COMPOSE_IGNORE_ORPHANS=true docker compose -f "${!yml_file_var}" up -d ${recreate:+--force-recreate} 2>&1 | tee -a "$LOGFILE"
}

dappnode_core_start() {
    log "DAppNode starting..."

    local comp start reason
    local pending=""
    # The dappmanager needs bind, and the user needs a VPN to see the dappmanager
    for comp in BIND DAPPMANAGER VPN WIREGUARD IPFS HTTPS WIFI NOTIFICATIONS PREMIUM; do
        start="${comp}_START"
        [[ "${!start-}" == "true" ]] || continue
        if ! start_package "$comp"; then
            reason="$(tail -n 1 "$LOGFILE")"
            warn "${comp} did not start"
            FAILED_PKGS+=("${comp} did not start: ${reason}")
            pending="${pending}${comp}"$'\n'
        fi
    done

    # The next run tries them again
    if [ -n "$pending" ]; then
        printf '%s' "$pending" >"$PENDING_FILE"
    else
        rm -f "$PENDING_FILE"
    fi
    log "DAppNode started"

    # Add profile sourcing to user's shell configuration
    add_profile_to_shell

    # Remove return from profile so it can be sourced in login shells
    sed_inplace '/return/d' "$DAPPNODE_PROFILE"

    # Download access_credentials script
    [ -f "$DAPPNODE_ACCESS_CREDENTIALS" ] || download_file "${DAPPNODE_ACCESS_CREDENTIALS}" "${DAPPNODE_ACCESS_CREDENTIALS_URL}" ||
        warn "Could not download ${DAPPNODE_ACCESS_CREDENTIALS_URL}. The command dappnode_connect will not work"

    # Linux-only: clean up rc.local
    if $IS_LINUX; then
        if [ -f "/etc/rc.local" ] && [ ! -f "${DAPPNODE_DIR}/.firstboot" ]; then
            sed_inplace '/\/usr\/src\/dappnode\/scripts\/dappnode_install.sh/d' /etc/rc.local 2>&1 | tee -a "$LOGFILE"
        fi
    fi

    # Display help message to the user
    log "Execute dappnode_help to see a full list with commands available"
}

# /sgx will only be installed on ISO's dappnode not on standalone script
installSgx() {
    if [ -d "/usr/src/dappnode/iso/sgx" ]; then
        # from sgx_linux_x64_driver_2.5.0_2605efa.bin
        /usr/src/dappnode/iso/sgx/sgx_linux_x64_driver.bin 2>&1 | tee -a "$LOGFILE" || warn "Could not install the SGX driver"
        /usr/src/dappnode/iso/sgx/enable_sgx 2>&1 | tee -a "$LOGFILE" || warn "Could not enable SGX"
    fi
}

# /extra_dpkg will only be installed on ISO's dappnode not on standalone script
installExtraDpkg() {
    if [ -d "/usr/src/dappnode/iso/extra_dpkg" ]; then
        dpkg -i /usr/src/dappnode/iso/extra_dpkg/*.deb 2>&1 | tee -a "$LOGFILE" || warn "Could not install the extra packages"
    fi
}

# The main user needs to be added to the docker group to be able to run docker commands without sudo
# Explained in: https://docs.docker.com/engine/install/linux-postinstall/
addUserToDockerGroup() {
    # UID is provided to the first regular user created in the system
    local user
    user=$(awk -F: '$3==1000 {print $1; exit}' /etc/passwd || true)

    # If USER is not found, warn the user and return
    if [ -z "$user" ]; then
        warn "Default user not found. Could not add it to the docker group."
        return
    fi

    if groups "$user" | grep &>/dev/null '\bdocker\b'; then
        log "User $user is already in the docker group"
        return
    fi

    # This step is already done in the dappnode_install_pre.sh script,
    # but it's not working in the Ubuntu ISO because the late-commands in the autoinstall.yaml
    # file are executed before the user is created.
    usermod -aG docker "$user"
    log "User $user added to the docker group"
}

##############################################
####             SCRIPT START             ####
##############################################

main() {
    parse_args "$@"
    validate_install_mode

    bootstrap_filesystem
    lock_installation
    clean_staging
    check_prereqs
    configure_static_ip
    ensure_profile_loaded
    resolve_packages

    echo "" 2>&1 | tee -a "$LOGFILE"
    log "##############################################"
    log "####          DAPPNODE INSTALLER          ####"
    log "##############################################"

    log "Building DAppNode Core if needed..."
    dappnode_core_build

    # Before any change: without network the node stays as it was
    log "Downloading DAppNode Core..."
    dappnode_core_download

    # --- Linux-only setup steps ---
    if $IS_LINUX; then
        # Only once: the user may have changed any of this later
        if [[ "${MINIMAL}" != "true" && "${LITE}" != "true" ]] && ! is_existing_node; then
            log "Creating swap memory..."
            addSwap

            log "Customizing login..."
            customMotd

            log "Installing extra packages..."
            installExtraDpkg

            if [ "$ARCH" == "amd64" ]; then
            log "Installing SGX modules..."
            installSgx

            log "Installing extra packages..."
            installExtraDpkg # TODO: Why is this being called twice?
        fi
    fi

        log "Adding user to docker group..."
        addUserToDockerGroup
    fi

    # --- Common steps (Linux and macOS) ---
    log "Creating dncore_network if needed..."
    docker network create --driver bridge --subnet 172.33.0.0/16 dncore_network 2>&1 | tee -a "$LOGFILE" || true

    log "Loading DAppNode Core..."
    dappnode_core_load
    dappnode_core_place

    # --- Start DAppNode ---
    if $IS_LINUX; then
        if [ ! -f "${DAPPNODE_DIR}/.firstboot" ]; then
            log "DAppNode installed"
            dappnode_core_start
            check_core_running
            print_vpn_access_credentials
        fi

        # Run test in interactive terminal (first boot only)
        if [ -f "${DAPPNODE_DIR}/.firstboot" ]; then
            apt-get update
            # A package upgrade may leave console-setup pending configuration.
            # Never let debconf open a hidden prompt while rc.local owns tty1.
            DEBIAN_FRONTEND=noninteractive apt-get install -y kbd
            openvt -s -w -- sudo -u root "${DAPPNODE_DIR}/scripts/dappnode_test_install.sh"
            exit 0
        fi
    fi

    if $IS_MACOS; then
        log "DAppNode installed"
        dappnode_core_start
        check_core_running
        print_vpn_access_credentials
    fi

    if [[ ${#FAILED_PKGS[@]} -gt 0 ]]; then
        error "DAppNode is installed, but some packages need attention. Run the installer again when it is solved:"
        printf '  %s\n' "${FAILED_PKGS[@]}" | tee -a "$LOGFILE"
        exit 3
    fi
}

main "$@"
