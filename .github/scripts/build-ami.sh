#!/usr/bin/env bash
# Builds the Dappnode AMI of one release with EC2 Image Builder and waits for it.
#
# Nothing shared is changed in AWS: each build gets its own image recipe, named after
# the release and the commit, and is started directly, without a pipeline. Running it
# twice for the same release and commit reuses the recipe and builds a second image.
#
# What must already exist in AWS: the infrastructure configuration (which instance
# builds the image) and the distribution configuration (regions, AMI name, who may
# launch it). The component is created from ami/component.yml when it is missing.
#
# Needs the AWS CLI v2 and jq, with credentials and AWS_REGION in the environment.
#
# Environment:
#   TAG         Required. The dappnode/DAppNode release to bake, e.g. v0.3.31.
#   SCRIPT_REF  Required. Full commit SHA whose scripts/dappnode_ami_build.sh runs on
#               the build instance. It must be pushed to GitHub.
#   INFRA_ARN   Required. Image Builder infrastructure configuration.
#   DIST_ARN    Required. Image Builder distribution configuration.
#   PARENT_IMAGE, VOLUME_SIZE_GB, TIMEOUT_MINUTES  Optional, see the defaults below.
set -euo pipefail

: "${TAG:?TAG is required, e.g. v0.3.31}"
: "${SCRIPT_REF:?SCRIPT_REF is required: the commit whose build script is run}"
: "${INFRA_ARN:?INFRA_ARN is required}"
: "${DIST_ARN:?DIST_ARN is required}"
: "${AWS_REGION:?AWS_REGION is required}"

VOLUME_SIZE_GB="${VOLUME_SIZE_GB:-16}"
TIMEOUT_MINUTES="${TIMEOUT_MINUTES:-75}"
PARENT_IMAGE="${PARENT_IMAGE:-arn:aws:imagebuilder:${AWS_REGION}:aws:image/ubuntu-server-24-lts-x86/x.x.x}"

COMPONENT_NAME="dappnode-ami-build"
# Raise this whenever ami/component.yml changes.
COMPONENT_VERSION="1.0.0"
COMPONENT_FILE="$(cd "$(dirname "$0")/../.." && pwd)/ami/component.yml"

log() { echo "$*" >&2; }
die() {
    echo "::error::$*" >&2
    exit 1
}

output() {
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
        echo "$1=$2" >>"$GITHUB_OUTPUT"
    fi
}

[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z][0-9A-Za-z.-]*)?$ ]] || die "'$TAG' is not a release tag like v0.3.31"
[[ "$SCRIPT_REF" =~ ^[0-9a-f]{40}$ ]] || die "SCRIPT_REF must be a full commit SHA, got '$SCRIPT_REF'"
[ -f "$COMPONENT_FILE" ] || die "$COMPONENT_FILE not found"

# Fail here, in seconds, and not twenty minutes into a build.
check_inputs_exist() {
    local file url
    for file in dappnode_profile.sh dappnode_install.sh dappnode_install_pre.sh dappnode_access_credentials.sh; do
        url="https://github.com/dappnode/DAppNode/releases/download/${TAG}/${file}"
        curl -fsSIL --retry 3 -o /dev/null "$url" || die "release ${TAG} has no ${file}: is it published?"
    done
    url="https://raw.githubusercontent.com/dappnode/DAppNode/${SCRIPT_REF}/scripts/dappnode_ami_build.sh"
    curl -fsSIL --retry 3 -o /dev/null "$url" || die "commit ${SCRIPT_REF} has no scripts/dappnode_ami_build.sh on GitHub"
}

# Prints the ARN of the component, creating it from ami/component.yml when missing.
ensure_component() {
    local version_arn="arn:aws:imagebuilder:${AWS_REGION}:${ACCOUNT_ID}:component/${COMPONENT_NAME}/${COMPONENT_VERSION}"
    local build_arn stored
    build_arn="$(aws imagebuilder list-component-build-versions --component-version-arn "$version_arn" \
        --query 'componentSummaryList[0].arn' --output text)"

    if [ "$build_arn" = "None" ] || [ -z "$build_arn" ]; then
        log "Creating component ${COMPONENT_NAME} ${COMPONENT_VERSION}"
        build_arn="$(aws imagebuilder create-component --name "$COMPONENT_NAME" \
            --semantic-version "$COMPONENT_VERSION" --platform Linux \
            --description "Runs scripts/dappnode_ami_build.sh of dappnode/DAppNode for one release." \
            --data "file://${COMPONENT_FILE}" --query componentBuildVersionArn --output text)"
    else
        # A version cannot be edited, so a changed file would silently not be used.
        stored="$(aws imagebuilder get-component --component-build-version-arn "$build_arn" \
            --query component.data --output text)"
        if [ "$stored" != "$(cat "$COMPONENT_FILE")" ]; then
            die "ami/component.yml differs from component ${COMPONENT_NAME} ${COMPONENT_VERSION} in AWS. Raise COMPONENT_VERSION in .github/scripts/build-ami.sh."
        fi
    fi
    echo "$build_arn"
}

# Prints the ARN of the recipe for this release and commit, creating it when missing.
ensure_recipe() {
    local component_arn="$1" name recipe_arn components
    name="$(echo "dappnode-ami-${TAG}-${SCRIPT_REF:0:7}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9\n' '-')"
    recipe_arn="arn:aws:imagebuilder:${AWS_REGION}:${ACCOUNT_ID}:image-recipe/${name}/1.0.0"

    if aws imagebuilder get-image-recipe --image-recipe-arn "$recipe_arn" >/dev/null 2>&1; then
        log "Reusing recipe ${name}"
        echo "$recipe_arn"
        return
    fi

    log "Creating recipe ${name}"
    components="$(jq -cn --arg arn "$component_arn" --arg tag "$TAG" --arg ref "$SCRIPT_REF" \
        '[{componentArn: $arn, parameters: [{name: "ReleaseTag", value: [$tag]}, {name: "ScriptRef", value: [$ref]}]}]')"
    aws imagebuilder create-image-recipe --name "$name" --semantic-version 1.0.0 \
        --description "Dappnode ${TAG}, built with dappnode/DAppNode@${SCRIPT_REF:0:7}" \
        --parent-image "$PARENT_IMAGE" --components "$components" \
        --block-device-mappings "[{\"deviceName\":\"/dev/sda1\",\"ebs\":{\"volumeSize\":${VOLUME_SIZE_GB},\"volumeType\":\"gp3\",\"deleteOnTermination\":true}}]" \
        --working-directory /tmp --query imageRecipeArn --output text
}

# Waits for the image and prints its final description as JSON.
wait_for_image() {
    local image_arn="$1" deadline status image last=""
    deadline=$(($(date +%s) + TIMEOUT_MINUTES * 60))
    while true; do
        image="$(aws imagebuilder get-image --image-build-version-arn "$image_arn" --query image --output json)"
        status="$(jq -r '.state.status' <<<"$image")"
        if [ "$status" != "$last" ]; then
            log "Image is ${status}"
            last="$status"
        fi
        case "$status" in
            AVAILABLE)
                echo "$image"
                return
                ;;
            FAILED | CANCELLED | DEPRECATED | DELETED)
                die "the image build ended as ${status}: $(jq -r '.state.reason // "no reason given"' <<<"$image")"
                ;;
        esac
        [ "$(date +%s)" -lt "$deadline" ] || die "the image build is still ${status} after ${TIMEOUT_MINUTES} minutes. It keeps running in AWS: ${image_arn}"
        sleep 30
    done
}

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"

check_inputs_exist
component_arn="$(ensure_component)"
recipe_arn="$(ensure_recipe "$component_arn")"

image_arn="$(aws imagebuilder create-image --image-recipe-arn "$recipe_arn" \
    --infrastructure-configuration-arn "$INFRA_ARN" --distribution-configuration-arn "$DIST_ARN" \
    --image-tests-configuration imageTestsEnabled=false \
    --tags "Release=${TAG},ScriptRef=${SCRIPT_REF}" \
    --query imageBuildVersionArn --output text)"
log "Started the build of ${TAG}. This usually takes 15 to 25 minutes."

image="$(wait_for_image "$image_arn")"
amis="$(jq -r '[.outputResources.amis[] | "\(.image) (\(.region))"] | join(", ")' <<<"$image")"
log "Built ${amis}"

output amis "$amis"
# The copy in this region, which is the one that can go to AWS Marketplace.
output ami_id "$(jq -r --arg region "$AWS_REGION" 'first(.outputResources.amis[] | select(.region == $region) | .image) // empty' <<<"$image")"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
        echo "## AMI of Dappnode ${TAG}"
        echo
        echo "| Region | AMI | Name |"
        echo "| --- | --- | --- |"
        jq -r '.outputResources.amis[] | "| \(.region) | `\(.image)` | \(.name) |"' <<<"$image"
        echo
        echo "Built with \`scripts/dappnode_ami_build.sh\` at \`${SCRIPT_REF:0:7}\`."
    } >>"$GITHUB_STEP_SUMMARY"
fi
echo "$amis"
