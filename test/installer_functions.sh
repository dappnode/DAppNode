#!/bin/bash

# Tests the functions of the installer that decide which version goes on a node and that keep the settings of its packages.
# It does not install anything, and docker is only used to read compose files. Run: bash test/installer_functions.sh

set -Eeuo pipefail

cd "$(dirname "$0")/.."

# The installer runs when it is sourced: load its functions only
for name in images_of version_of is_newer valid_compose keep_settings; do
    eval "$(awk -v name="$name" '$0 == name "() {", /^}/' scripts/dappnode_install.sh)"
done

test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT

error() { echo "$*" >&2; }

fail() {
    echo "FAIL: $1"
    exit 1
}

check() { # check <description> <actual> <expected>
    [ "$2" = "$3" ] || fail "$1: got '$2', expected '$3'"
    echo "ok: $1"
}

# is_newer
is_newer 0.2.132 0.2.131 || fail "0.2.132 is newer than 0.2.131"
is_newer 0.2.100 0.2.99 || fail "0.2.100 is newer than 0.2.99"
! is_newer 0.2.131 0.2.132 || fail "0.2.131 is not newer than 0.2.132"
! is_newer 0.2.132 0.2.132 || fail "a version is not newer than itself"
echo "ok: is_newer"

# version_of
printf 'services:\n  a:\n    image: a.pkg.dnp.dappnode.eth:0.1.6\n  b:\n    image: "b.pkg.dnp.dappnode.eth:0.1.6"\n' >"$test_dir/multi.yml"
check "version of a package with several services" "$(version_of "$test_dir/multi.yml")" 0.1.6
check "images of a package with several services" "$(images_of "$test_dir/multi.yml" | wc -l | tr -d ' ')" 2
printf 'services:\n  a:\n    image: a.dnp.dappnode.eth:my_branch\n' >"$test_dir/dev.yml"
check "a development build has no version" "$(version_of "$test_dir/dev.yml")" ""

# keep_settings
cat >"$test_dir/container.env" <<'END'
PATH=/usr/bin
LOG_LEVEL=debug
PASSWORD=a#b: "c" 'd' $e \f&g
PEERS=one,two,three
EMPTY=
UNKNOWN=not in the compose file
END
containers_of() { echo container; }
docker() {
    if [ "$1" = inspect ]; then cat "$test_dir/container.env"; else command docker "$@"; fi
}

compose() { # compose <version> <extra line>...
    local version="$1"
    shift
    printf '%s\n' 'services:' '  dappmanager.dnp.dappnode.eth:' "    image: dappmanager.dnp.dappnode.eth:${version}" \
        '    container_name: DAppNodeCore-dappmanager.dnp.dappnode.eth' "$@" '    cap_add:' '      - NET_ADMIN' '    environment:' \
        '      - LOG_LEVEL=info' '      - PASSWORD=default' '      - PEERS' '      - EMPTY=default' '      - NEW=new'
}

value() { # value <key>: as docker compose reads it from the new compose file
    command docker compose -f "$test_dir/new.yml" config --format json | jq -r ".services[].environment.$1"
}

compose 0.2.1 '    ports:' '      - "8080:80"' '      - "8443:443"' >"$test_dir/current.yml"
compose 0.2.2 >"$test_dir/new.yml"
keep_settings DAPPMANAGER "$test_dir/new.yml" "$test_dir/current.yml"
check "the version is the new one" "$(version_of "$test_dir/new.yml")" 0.2.2
check "a value is kept" "$(value LOG_LEVEL)" debug
check "a value with special characters is kept" "$(value PASSWORD)" "a#b: \"c\" 'd' \$\$e \\f&g"
check "a variable without value takes the one of the container" "$(value PEERS)" one,two,three
check "an empty value is kept" "$(value EMPTY)" ""
check "a new variable has its default value" "$(value NEW)" new
check "unknown variables are not added" "$(value UNKNOWN)" null
check "the ports are kept" "$(command docker compose -f "$test_dir/new.yml" config --format json | jq -c '[.services[].ports[].published]')" '["8080","8443"]'

compose 0.2.2 >"$test_dir/new.yml"
keep_settings DAPPMANAGER "$test_dir/new.yml" "$test_dir/missing.yml"
check "the values are kept without the current compose file" "$(value LOG_LEVEL)" debug
check "the files with the values are removed" "$(find "$test_dir" -name 'new.yml.*')" ""

echo "All tests passed"
