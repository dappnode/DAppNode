#!/bin/bash

# Execute script with flag UPDATE to update the host: ./dappnode_install_pre.sh UPDATE

# This script also runs from unattended ISO late-commands, where debconf has no
# terminal on which it can safely ask package-configuration questions.
export DEBIAN_FRONTEND=noninteractive

DAPPNODE_DIR="/usr/src/dappnode"
LOGS_DIR="$DAPPNODE_DIR/logs"
lsb_dist="$(. /etc/os-release && echo "$ID")"

detect_installation_type() {
    if [ -f "${DAPPNODE_DIR}/iso_install.log" ]; then
        LOG_FILE="${LOGS_DIR}/iso_install.log"
        rm -f "${DAPPNODE_DIR}/iso_install.log"
        ISO_INSTALLATION=true
    else
        LOG_FILE="${LOGS_DIR}/install.log"
        ISO_INSTALLATION=false
    fi
}

add_docker_repo() {
    apt-get update -y

    # Add Docker GPG key
    apt-get install -y ca-certificates curl lsb-release | tee -a $LOG_FILE
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL "https://download.docker.com/linux/${lsb_dist}/gpg" -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc

    # Add the repository to APT sources
    echo \
        "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$lsb_dist $(lsb_release -cs) stable" |
        tee /etc/apt/sources.list.d/docker.list >/dev/null

    apt-get update -y
}

# DOCKER INSTALLATION
# Any other docker, containerd or runc package is replaced: they conflict with these ones
install_docker() {
    apt-get update -y
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin | tee -a $LOG_FILE

    # Ensure xz is installed
    [ -f "/usr/bin/xz" ] || (apt-get install -y xz-utils)

    # Not working in Ubuntu ISO because the user is not created before executing late-commands
    USER=$(awk -F: '$3 == 1000 {print $1; exit}' /etc/passwd)
    [ -z "$USER" ] || usermod -aG docker "$USER"

    # Disable check if ISO installation since it is not possible to check in this way
    if [ "$ISO_INSTALLATION" = "false" ]; then
        # Validate the installation of docker
        if docker -v; then
            echo -e "\e[32m \n\n Verified docker installation \n\n \e[0m" 2>&1 | tee -a $LOG_FILE
        else
            echo -e "\e[31m \n\n ERROR: docker is not installed \n\n Please re-install it \n\n \e[0m" 2>&1 | tee -a $LOG_FILE
            exit 1
        fi
    fi
}

# Docker is installed, but without the compose plugin, as with the docker.io package
add_docker_compose() {
    local containers

    if dpkg -s docker-ce 2>/dev/null | grep -q "^Status: install ok installed"; then
        apt-get install -y docker-compose-plugin | tee -a $LOG_FILE
    elif containers="$(docker ps -aq 2>/dev/null)" && [ -z "$containers" ]; then
        install_docker
    else
        # Replacing docker stops every container, also the ones that are not from DAppNode: let the user decide
        echo -e "\e[31m \n\n ERROR: the installed docker does not have the compose plugin, which DAppNode needs \n\n \e[0m"
        echo "It has to be replaced, which stops every container of this host. To replace it, run:"
        echo "  sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin"
        echo "Then run this script again"
        exit 1
    fi

    if ! docker compose version; then
        echo -e "\e[31m \n\n ERROR: could not install the docker compose plugin \n\n \e[0m"
        exit 1
    fi
}

# DOCKER-COMPOSE FOR LEGACY SCRIPTS, SHOULD BE REMOVED EVENTUALLY
alias_docker_compose() {
    cat >/usr/local/bin/docker-compose <<EOL
#!/bin/bash
docker compose "\$@"
EOL
    chmod +x /usr/local/bin/docker-compose
}

# WIREGUARD INSTALLATION
install_wireguard_dkms() {
    apt-get update -y

    apt-get install wireguard-dkms -y | tee -a $LOG_FILE

    if modprobe wireguard >/dev/null 2>&1; then
        echo -e "\e[32m \n\n Verified wiregurd-dkms installation \n\n \e[0m" 2>&1 | tee -a $LOG_FILE
    else
        echo -e "\e[31m \n\n WARNING: wireguard kernel module is not installed, Wireguard DAppNode package might not work! \n\n \e[0m" 2>&1 | tee -a $LOG_FILE
    fi
}

# LSOF INSTALLATION: used to scan host port 80 in use, https package installation will deppend on it
install_lsof() {
    apt-get update -y
    apt-get install lsof -y | tee -a $LOG_FILE
    if lsof -v >/dev/null 2>&1; then
        echo -e "\e[32m \n\n Verified lsof installation \n\n \e[0m" 2>&1 | tee -a $LOG_FILE
    else
        echo -e "\e[31m \n\n WARNING: lsof not installed, HTTPS DAppNode package might not be installed! \n\n \e[0m" 2>&1 | tee -a $LOG_FILE
    fi
}

# IPTABLES INSTALLATION: mandatory for docker, on bullseye is not installed by default
install_iptables() {
    apt-get update -y
    apt-get install iptables -y | tee -a $LOG_FILE
    if iptables -v >/dev/null 2>&1; then
        echo -e "\e[32m \n\n Verified iptables installation \n\n \e[0m" 2>&1 | tee -a $LOG_FILE
    else
        echo -e "\e[31m \n\n WARNING: iptables not installed, Docker may not work! \n\n \e[0m" 2>&1 | tee -a $LOG_FILE
    fi
}

# The Debian installer comments out the install media's cdrom: APT source only
# after the late-commands have run. Until then apt-get update fails on it, so
# disable it now as the installer would (apt-setup/disable-cdrom-entries).
disable_iso_cdrom_sources() {
    [ "$ISO_INSTALLATION" = "true" ] || return 0
    local sources_file
    for sources_file in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
        [ -f "$sources_file" ] || continue
        sed -i -E 's/^(deb(-src)?[[:space:]]+(\[[^]]*\][[:space:]]+)?cdrom:)/# \1/' "$sources_file"
    done
}

# HOST UPDATE
host_update() {
    disable_iso_cdrom_sources
    # Process substitution keeps apt-get's exit status while still logging its
    # output. A regular pipeline would return tee's status and hide dpkg errors.
    apt-get update > >(tee -a "$LOG_FILE") 2>&1 || return $?
    apt-get -y upgrade > >(tee -a "$LOG_FILE") 2>&1
}

check_ubuntu_connectivity() {
    { netplan get | grep "dhcp4: true" &>/dev/null; } ||
        echo "WARNING: no network interface with DHCP found in netplan. Ignore this if the network of this host is configured in another way"
}

check_debian_connectivity() {
    { [ -f /etc/network/interfaces ] && grep "iface en.* inet dhcp" /etc/network/interfaces &>/dev/null; } ||
        echo "WARNING: no network interface with DHCP found in /etc/network/interfaces. Ignore this if the network of this host is configured in another way"
}

add_debian_missing_interfaces() {
    # shellcheck disable=SC2013
    for IFACE in $(grep "en.*" /usr/src/dappnode/hotplug); do
        # shellcheck disable=SC2143
        if [[ $(grep -L "$IFACE" /etc/network/interfaces) ]]; then
            {
                echo "# $IFACE"
                echo "allow-hotplug $IFACE"
                echo "iface $IFACE inet dhcp"
            } >>/etc/network/interfaces
        fi
    done
}

##############################################
####             SCRIPT START             ####
##############################################

detect_installation_type

# Ensure paths exist
mkdir -p $DAPPNODE_DIR
mkdir -p $LOGS_DIR

touch $LOG_FILE

# Only update && upgrade host if needed
if [ "$1" == "UPDATE" ]; then
    echo -e "\e[32m \n\n Updating && upgrading host \n\n \e[0m" 2>&1 | tee -a $LOG_FILE
    if ! host_update; then
        echo -e "\e[31m \n\n ERROR: host update failed \n\n \e[0m" 2>&1 | tee -a "$LOG_FILE"
        exit 1
    fi
fi

if find /etc/apt/ \( -name "*.list" -o -name "*.sources" \) -print0 | xargs --null cat | grep -q "https://download.docker.com/linux/$lsb_dist"; then
    echo -e "\e[32m \n\n docker repo is already added \n\n \e[0m" 2>&1 | tee -a $LOG_FILE
else
    add_docker_repo | tee -a $LOG_FILE
fi

# Only install docker if needed
if docker compose version >/dev/null 2>&1; then
    echo -e "\e[32m \n\n docker is already installed \n\n \e[0m" 2>&1 | tee -a $LOG_FILE
else
    if docker -v >/dev/null 2>&1; then
        add_docker_compose 2>&1 | tee -a $LOG_FILE
    else
        install_docker 2>&1 | tee -a $LOG_FILE
    fi
    # The exit of the functions above only ends their side of the pipe
    [ "${PIPESTATUS[0]}" -eq 0 ] || [ "$ISO_INSTALLATION" = "true" ] || exit 1
fi

# Only install wireguard-dkms if needed
if modprobe wireguard >/dev/null 2>&1; then
    echo -e "\e[32m \n\n wireguard-dkms is already installed \n\n \e[0m" 2>&1 | tee -a $LOG_FILE
else
    install_wireguard_dkms 2>&1 | tee -a $LOG_FILE
fi

# Only install lsof if needed
if lsof -v >/dev/null 2>&1; then
    echo -e "\e[32m \n\n lsof is already installed \n\n \e[0m" 2>&1 | tee -a $LOG_FILE
else
    install_lsof 2>&1 | tee -a $LOG_FILE
fi

## Add or Update Network Configuration Based on OS
if [ "$lsb_dist" = "ubuntu" ]; then
    check_ubuntu_connectivity
else
    check_debian_connectivity
    add_debian_missing_interfaces
fi
