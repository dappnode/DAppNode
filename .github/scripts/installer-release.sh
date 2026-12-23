#!/usr/bin/env bash
# Keeps the installer's package versions in step with the core package on-chain.
#
#   installer-release.sh plan    Rewrite the profile with the versions of the latest
#                                core published on-chain.
#   installer-release.sh check   Decide whether the checked-out profile is a release:
#                                it is when it matches that core.
#   installer-release.sh table   Print the profile's versions as Markdown table rows.
#
# The chain is the source of truth. A GitHub release of a package exists before its
# version is published, so GitHub releases are never used to choose a version.
#
# Where each version comes from:
#   - bind, ipfs, vpn, dappmanager, wifi, wireguard: the version core pins.
#   - notifications, premium: the content hash of the version core pins. They are
#     installed from IPFS because their GitHub releases are not public.
#   - https: its own latest on-chain version. Core does not pin it.
#
# plan and check need bash, jq, curl and cast (Foundry). table needs only bash.
#
# Environment (all optional):
#   RPC_URL       Ethereum mainnet RPC.
#   IPFS_GATEWAY  Gateway used to read the manifest of the on-chain core.
#   PROFILE       Path of the profile to read and rewrite.
#   plan:  PR_BODY_FILE  Where to write the pull request description.
#   check: STRICT        true to fail, instead of skipping, when the profile does not
#                        match the on-chain core.
set -euo pipefail

RPC_URL="${RPC_URL:-https://web3.dappnode.net}"
IPFS_GATEWAY="${IPFS_GATEWAY:-https://gateway.ipfs.dappnode.io}"
PROFILE="${PROFILE:-.dappnode_profile}"

REGISTRY_SUFFIX=".dnp.dappnode.eth"
CORE_NAME="core${REGISTRY_SUFFIX}"
PINNED_BY_CORE="BIND IPFS VPN DAPPMANAGER WIFI WIREGUARD"
HASHED_BY_CORE="NOTIFICATIONS PREMIUM"
OWN_LATEST="HTTPS"
ALL_PACKAGES="BIND IPFS VPN DAPPMANAGER WIFI HTTPS WIREGUARD NOTIFICATIONS PREMIUM"

SEMVER_RE='^[0-9]+\.[0-9]+\.[0-9]+$'
IPFS_RE='^/ipfs/[A-Za-z0-9]+$'

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

log() { echo "$*" >&2; }
die() {
    log "ERROR: $*"
    exit 1
}

# Writes a step output when running in GitHub Actions and always logs it.
output() {
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
        echo "$1=$2" >>"$GITHUB_OUTPUT"
    fi
    log "output: $1=$2"
}

is_semver() { [[ "$1" =~ $SEMVER_RE ]]; }

package_name() { echo "$(echo "$1" | tr '[:upper:]' '[:lower:]')${REGISTRY_SUFFIX}"; }

# Prints the address of a package's APM repo, resolved through ENS.
repo_address() {
    local name="$1" cache="$WORK_DIR/address-$1" out attempt
    if [ -s "$cache" ]; then
        cat "$cache"
        return
    fi
    for attempt in 1 2 3; do
        if out="$(cast resolve-name "$name" --rpc-url "$RPC_URL" 2>&1)" && [[ "$out" =~ ^0x[0-9a-fA-F]{40}$ ]]; then
            echo "$out" | tee "$cache"
            return
        fi
        if grep -q "ens name not found" <<<"$out"; then
            log "ERROR: $name has no APM repo on mainnet"
            return 1
        fi
        sleep $((attempt * 2))
    done
    log "ERROR: could not resolve $name through $RPC_URL: $out"
    return 1
}

# Runs a version getter on a package's APM repo. Prints "<version> <contentURI>", or
# REVERTED when the call reverts, which is how the repo says a version does not exist.
# Fails on anything else, so an RPC outage is never read as "not published".
apm_call() {
    local name="$1" address out attempt version uri
    shift
    address="$(repo_address "$name")" || return 1
    for attempt in 1 2 3; do
        out="$(cast call "$address" "$@" --rpc-url "$RPC_URL" 2>&1)" || true
        if [[ "$(sed -n 1p <<<"$out")" =~ ^\[[0-9]+,\ [0-9]+,\ [0-9]+\]$ ]]; then
            version="$(sed -n 1p <<<"$out" | tr -d '[] ' | tr ',' '.')"
            uri="$(cast to-ascii "$(sed -n 3p <<<"$out")")"
            echo "$version $uri"
            return
        fi
        if grep -q "execution reverted" <<<"$out"; then
            echo REVERTED
            return
        fi
        sleep $((attempt * 2))
    done
    log "ERROR: call to the APM repo of $name failed through $RPC_URL: $out"
    return 1
}

# Prints "<version> <contentURI>" of a package's latest on-chain version.
apm_latest() {
    local result
    result="$(apm_call "$1" 'getLatest()(uint16[3],address,bytes)')" ||
        die "could not read the latest on-chain version of $1"
    [ "$result" != REVERTED ] || die "$1 has no version published on-chain"
    echo "$result"
}

# Prints "<version> <contentURI>" of an exact version, or REVERTED when it is not
# published on-chain.
apm_version() {
    apm_call "$1" 'getBySemanticVersion(uint16[3])(uint16[3],address,bytes)' "[${2//./,}]" ||
        die "could not check whether $1 $2 is on-chain"
}

# Prints the manifest of the core version that is currently on-chain.
fetch_onchain_manifest() {
    local uri="$1" manifest
    manifest="$(curl -fsSL --retry 4 --retry-all-errors --max-time 60 "${IPFS_GATEWAY%/}${uri}/dappnode_package.json")" ||
        die "could not read the on-chain core manifest at ${uri} from ${IPFS_GATEWAY}"
    jq -e '.name and .version' >/dev/null <<<"$manifest" || die "the on-chain core manifest at ${uri} is not valid"
    echo "$manifest"
}

# Prints the value of <PACKAGE>_VERSION in the profile. Handles both forms the profile
# uses: "${BIND_VERSION:-0.2.16}" and a bare "/ipfs/...".
profile_get() {
    sed -nE "s/^export ${1}_VERSION=\"(\\\$\{[A-Z_]+:-)?([^}\"]*)\}?\".*$/\2/p" "$PROFILE"
}

profile_set() {
    local package="$1" value="$2" tmp
    tmp="$(mktemp "$WORK_DIR/profile.XXXXXX")"
    sed -E "s|^(export ${package}_VERSION=\"(\\\$\{[A-Z_]+:-)?)[^}\"]*(\}?\".*)$|\1${value}\3|" "$PROFILE" >"$tmp"
    cat "$tmp" >"$PROFILE"
    [ "$(profile_get "$package")" = "$value" ] || die "could not set ${package}_VERSION to $value in $PROFILE"
}

# Reads the latest on-chain core into CORE_VERSION and CORE_MANIFEST.
load_onchain_core() {
    local latest uri
    latest="$(apm_latest "$CORE_NAME")" || exit 1
    read -r CORE_VERSION uri <<<"$latest"
    is_semver "$CORE_VERSION" || die "could not read the latest on-chain version of $CORE_NAME"
    CORE_MANIFEST="$(fetch_onchain_manifest "$uri")" || exit 1
    log "On-chain core: $CORE_VERSION ($uri)"
}

# Prints the version of a package that the on-chain core pins.
core_pin() {
    local name pin
    name="$(package_name "$1")"
    pin="$(jq -r --arg n "$name" '(.dependencies[$n] // .optionalDependencies[$n]) // empty' <<<"$CORE_MANIFEST")"
    is_semver "$pin" || die "core $CORE_VERSION does not pin an exact version of $name (found '${pin}')"
    echo "$pin"
}

# Prints the value the profile should hold for a package that core pins: the pinned
# version, or its on-chain content hash for the packages installed from IPFS.
expected_from_core() {
    local package="$1" pin result uri
    pin="$(core_pin "$package")" || exit 1
    case " $HASHED_BY_CORE " in
        *" $package "*)
            result="$(apm_version "$(package_name "$package")" "$pin")" || exit 1
            [ "$result" != REVERTED ] || die "core $CORE_VERSION pins $(package_name "$package") $pin, which is not on-chain"
            uri="${result#* }"
            [[ "$uri" =~ $IPFS_RE ]] || die "$(package_name "$package") $pin has an unexpected content URI '$uri'"
            echo "$uri"
            ;;
        *) echo "$pin" ;;
    esac
}

cmd_plan() {
    local body_file="${PR_BODY_FILE:-$WORK_DIR/pr-body.md}"
    local package current target rows="" changed=false
    load_onchain_core

    for package in $ALL_PACKAGES; do
        current="$(profile_get "$package")"
        [ -n "$current" ] || die "${package}_VERSION not found in $PROFILE"
        case " $OWN_LATEST " in
            *" $package "*)
                target="$(apm_latest "$(package_name "$package")")" || exit 1
                target="${target%% *}"
                is_semver "$target" || die "could not read the latest on-chain version of $(package_name "$package")"
                ;;
            *) target="$(expected_from_core "$package")" || exit 1 ;;
        esac
        if [ "$current" != "$target" ]; then
            profile_set "$package" "$target"
            changed=true
            rows="${rows}| $(package_name "$package") | \`${current}\` | \`${target}\` |"$'\n'
        fi
        log "$(package_name "$package"): $current -> $target"
    done

    {
        echo "Brings the installer's package versions in line with core **${CORE_VERSION}**, the latest published on-chain."
        echo
        if [ "$changed" = true ]; then
            echo "| Package | Before | After |"
            echo "| --- | --- | --- |"
            printf '%s' "$rows"
        else
            echo "The profile already matches."
        fi
        echo
        echo "The install test and the ISO end-to-end tests on this pull request run with these versions. Merging it builds the ISOs and creates the pre-release \`v${CORE_VERSION}\`."
        echo
        echo "This pull request is rewritten whenever a newer core is published."
    } >"$body_file"

    output core "$CORE_VERSION"
    output changed "$changed"
    output title "Update core package versions to core ${CORE_VERSION}"
    output body_file "$body_file"
    log "----"
    cat "$body_file" >&2
}

cmd_check() {
    local strict="${STRICT:-false}"
    local package current expected result mismatches=""
    load_onchain_core

    for package in $PINNED_BY_CORE $HASHED_BY_CORE; do
        current="$(profile_get "$package")"
        expected="$(expected_from_core "$package")" || exit 1
        if [ "$current" != "$expected" ]; then
            mismatches="${mismatches}$(package_name "$package") is ${current:-missing}, core ${CORE_VERSION} needs ${expected}; "
        fi
    done
    for package in $OWN_LATEST; do
        current="$(profile_get "$package")"
        is_semver "$current" || die "${package}_VERSION is '$current', not an exact version"
        result="$(apm_version "$(package_name "$package")" "$current")" || exit 1
        if [ "$result" = REVERTED ]; then
            mismatches="${mismatches}$(package_name "$package") ${current} is not on-chain; "
        fi
    done

    if [ -n "$mismatches" ]; then
        if [ "$strict" = true ]; then
            die "the profile does not match core ${CORE_VERSION}: ${mismatches%; }"
        fi
        echo "::warning::No release: the profile does not match core ${CORE_VERSION}: ${mismatches%; }. Merge the proposed versions pull request."
        output release false
        return
    fi

    output release true
    output tag "v${CORE_VERSION}"
}

cmd_table() {
    local package
    for package in $ALL_PACKAGES; do
        echo "| $(package_name "$package") | $(profile_get "$package") |"
    done
}

[ -f "$PROFILE" ] || die "$PROFILE not found"

case "${1:-}" in
    plan | check)
        for tool in jq curl cast; do
            command -v "$tool" >/dev/null || die "$tool is required"
        done
        "cmd_$1"
        ;;
    table) cmd_table ;;
    *) die "usage: $0 plan|check|table" ;;
esac
