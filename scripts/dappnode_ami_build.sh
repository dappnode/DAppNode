#!/usr/bin/env bash
# Prepares an EC2 instance to become the Dappnode AMI. It runs as root on the build
# instance, started by the Image Builder component in ami/component.yml.
#
# Dappnode is not installed here. An install creates keys, credentials and addresses
# that must be different on every machine, so the image only carries what makes the
# first boot fast and repeatable:
#   - Docker and the other prerequisites, installed by the release's own
#     dappnode_install_pre.sh;
#   - the release's profile, installer and access credentials script;
#   - the core package images of that release, so the first boot does not download them;
#   - a service that runs the installer once, on the first boot of each instance.
#
# Everything comes from one release, so an image never mixes versions.
#
# Environment:
#   RELEASE_TAG  Required. The dappnode/DAppNode release to bake, e.g. v0.3.31.
#   RELEASE_URL  Optional. Where that release's files are downloaded from.
set -euo pipefail

: "${RELEASE_TAG:?RELEASE_TAG is required, e.g. v0.3.31}"
RELEASE_URL="${RELEASE_URL:-https://github.com/dappnode/DAppNode/releases/download/${RELEASE_TAG}}"

DAPPNODE_DIR="${DAPPNODE_DIR:-/usr/src/dappnode}"
DNCORE_DIR="${DAPPNODE_DIR}/DNCORE"
SCRIPTS_DIR="${DAPPNODE_DIR}/scripts"
LOGS_DIR="${DAPPNODE_DIR}/logs"
FIRST_BOOT_MARKER="${DAPPNODE_DIR}/.ami-firstboot"

# Packages the installer downloads on a full install. The ones the profile points at
# IPFS are left for the first boot, which reads their version from the manifest.
PACKAGES=(HTTPS BIND IPFS VPN WIREGUARD DAPPMANAGER WIFI NOTIFICATIONS PREMIUM)
# Same list as the installer and the ISO.
CONTENT_HASH_PACKAGES=(geth besu nethermind erigon prysm teku lighthouse nimbus lodestar)

log() { echo "[ami-build] $*"; }
die() {
    echo "[ami-build] ERROR: $*" >&2
    exit 1
}

# Downloads to a temporary name first: the installer treats any file that exists as
# a finished download, so a partial one would only fail later, on the first boot.
fetch() {
    local url="$1" dest="$2"
    curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 -o "${dest}.part" "$url" ||
        die "could not download $url"
    [ -s "${dest}.part" ] || die "$url is empty"
    mv "${dest}.part" "$dest"
}

# Prints the value the profile gives a variable. The version variables end at the
# ISOBUILD marker. A subshell keeps the profile from changing this script's own.
profile_value() {
    (
        set +u
        # shellcheck disable=SC1090
        source <(sed '/^#!ISOBUILD/q' "${DNCORE_DIR}/.dappnode_profile") >/dev/null 2>&1
        printf '%s' "${!1}"
    )
}

install_prerequisites() {
    log "Installing prerequisites with the release's dappnode_install_pre.sh"
    apt-get update -y
    apt-get install -y ca-certificates curl

    fetch "${RELEASE_URL}/dappnode_install_pre.sh" "${SCRIPTS_DIR}/dappnode_install_pre.sh"
    chmod +x "${SCRIPTS_DIR}/dappnode_install_pre.sh"
    "${SCRIPTS_DIR}/dappnode_install_pre.sh"

    # That script logs its failures and carries on, so check what it had to install.
    docker --version >/dev/null 2>&1 || die "Docker is not installed"
    docker compose version >/dev/null 2>&1 || die "the Docker Compose plugin is not installed"
    local tool
    for tool in lsof xz iptables; do
        command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed"
    done
    systemctl enable docker.service >/dev/null
}

download_release_files() {
    log "Downloading the files of release ${RELEASE_TAG}"
    fetch "${RELEASE_URL}/dappnode_profile.sh" "${DNCORE_DIR}/.dappnode_profile"
    fetch "${RELEASE_URL}/dappnode_install.sh" "${SCRIPTS_DIR}/dappnode_install.sh"
    fetch "${RELEASE_URL}/dappnode_access_credentials.sh" "${SCRIPTS_DIR}/dappnode_access_credentials.sh"
    chmod +x "${SCRIPTS_DIR}/dappnode_install.sh" "${SCRIPTS_DIR}/dappnode_access_credentials.sh"
}

# File names and URLs must match resolve_packages in dappnode_install.sh, which looks
# for these files before it downloads anything.
download_core_packages() {
    local arch="${1:-}" package name version base_url
    [ -n "$arch" ] || arch="$(dpkg --print-architecture)"

    for package in "${PACKAGES[@]}"; do
        name="$(echo "$package" | tr '[:upper:]' '[:lower:]')"
        version="$(profile_value "${package}_VERSION")"
        [ -n "$version" ] || die "the profile of ${RELEASE_TAG} does not set ${package}_VERSION"

        if [[ "$version" == /ipfs/* || "$version" == ipfs/* || "$version" == dev:* ]]; then
            log "${name}: ${version} is not a GitHub release, left for the first boot"
            continue
        fi
        [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "${package}_VERSION is '${version}', not a version"

        log "${name}: downloading ${version}"
        base_url="https://github.com/dappnode/DNP_${package}/releases/download/v${version}"
        fetch "${base_url}/${name}.dnp.dappnode.eth_${version}_linux-${arch}.txz" \
            "${DNCORE_DIR}/${name}.dnp.dappnode.eth_${version}_linux-${arch}.txz"
        fetch "${base_url}/docker-compose.yml" "${DNCORE_DIR}/docker-compose-${name}.yml"
        fetch "${base_url}/dappnode_package.json" "${DNCORE_DIR}/dappnode_package-${name}.json"
    done
}

# The installer keeps this file if it exists, so it must be complete or absent.
download_content_hashes() {
    local hash_file="${DNCORE_DIR}/packages-content-hash.csv" package hash
    log "Downloading the content hashes of the staking clients"
    rm -f "$hash_file" "${hash_file}.part"
    for package in "${CONTENT_HASH_PACKAGES[@]}"; do
        hash="$(curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 \
            "https://github.com/dappnode/DAppNodePackage-${package}/releases/latest/download/content-hash")" ||
            die "could not download the content hash of ${package}"
        [ -n "$hash" ] || die "the content hash of ${package} is empty"
        echo "${package}.dnp.dappnode.eth,${hash}" >>"${hash_file}.part"
    done
    mv "${hash_file}.part" "$hash_file"
}

# The marker is removed only after a successful install. An install that fails, for
# example without network, is retried a few times and then again on the next boot.
#
# The output stays in the journal and off the console: the installer prints the VPN
# credentials, and on EC2 the console log can be read through the AWS API.
install_first_boot_service() {
    log "Setting the installer to run on the first boot"
    cat >"${SCRIPTS_DIR}/dappnode_ami_firstboot.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
${SCRIPTS_DIR}/dappnode_install.sh
rm -f ${FIRST_BOOT_MARKER}
EOF
    chmod +x "${SCRIPTS_DIR}/dappnode_ami_firstboot.sh"

    cat >/etc/systemd/system/dappnode-firstboot.service <<EOF
[Unit]
Description=Install Dappnode on the first boot of this instance
Wants=network-online.target
After=network-online.target docker.service cloud-init.service
Requires=docker.service
ConditionPathExists=${FIRST_BOOT_MARKER}
StartLimitIntervalSec=30min
StartLimitBurst=4

[Service]
Type=oneshot
Environment=HOME=/root
Environment=DEBIAN_FRONTEND=noninteractive
ExecStart=${SCRIPTS_DIR}/dappnode_ami_firstboot.sh
Restart=on-failure
RestartSec=30
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable dappnode-firstboot.service >/dev/null
    echo "$RELEASE_TAG" >"${DAPPNODE_DIR}/.ami-release"
    touch "$FIRST_BOOT_MARKER"
}

main() {
    [ "$(id -u)" -eq 0 ] || die "this script must run as root"
    export DEBIAN_FRONTEND=noninteractive
    mkdir -p "$DNCORE_DIR" "$SCRIPTS_DIR" "$LOGS_DIR"
    exec > >(tee -a "${LOGS_DIR}/ami_build.log") 2>&1

    log "Building the image of Dappnode ${RELEASE_TAG}"
    install_prerequisites
    download_release_files
    download_core_packages
    download_content_hashes
    install_first_boot_service

    log "Done. Cached files:"
    du -sh "$DNCORE_DIR"
}

# Sourcing the file defines the functions without running them, which is how the
# download steps are tried without a build instance.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
