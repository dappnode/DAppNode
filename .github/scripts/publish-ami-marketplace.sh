#!/usr/bin/env bash
# Adds an AMI to the Dappnode product in AWS Marketplace as a new version and waits
# for AWS to accept it.
#
# Only the AMI, the version title and the release notes are new. What buyers read
# (usage instructions, recommended instance type, security group, operating system)
# is copied from the newest public version of the product, so that text is edited in
# the Marketplace Management Portal and not here. If the base image moves to another
# operating system version, publish that one version by hand.
#
# AWS copies the AMI and scans it before the version goes public, which takes from a
# few minutes to a few hours. Subscribers of the product get an email when it does. A
# version cannot be deleted afterwards, only restricted.
#
# Needs the AWS CLI v2 and jq, with credentials in the environment. The Marketplace
# catalog lives in us-east-1 only, and so must the AMI.
#
# Environment:
#   TAG              Required. The dappnode/DAppNode release in the AMI, e.g. v0.3.31.
#   AMI_ID           Required. The AMI to publish, in us-east-1, owned by this account.
#   PRODUCT_ID       Required. The Marketplace product, e.g. prod-abcdefghijklm.
#   INTENT           APPLY (default) publishes. VALIDATE only checks the request.
#   ACCESS_ROLE_ARN  Optional. Role that Marketplace assumes to read the AMI. Defaults
#                    to the role AWSMarketplaceAssetIngestion of this account.
#   TIMEOUT_MINUTES  Optional. How long to wait for AWS, 50 by default.
set -euo pipefail

: "${TAG:?TAG is required, e.g. v0.3.31}"
: "${AMI_ID:?AMI_ID is required}"
: "${PRODUCT_ID:?PRODUCT_ID is required: the Marketplace product to add the version to}"

INTENT="${INTENT:-APPLY}"
TIMEOUT_MINUTES="${TIMEOUT_MINUTES:-50}"
POLL_SECONDS="${POLL_SECONDS:-60}"
CATALOG_REGION="us-east-1"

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

summary() {
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
        printf '%s\n' "$@" >>"$GITHUB_STEP_SUMMARY"
    fi
}

catalog() {
    local command="$1"
    shift
    aws marketplace-catalog "$command" --catalog AWSMarketplace --region "$CATALOG_REGION" "$@"
}

[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z][0-9A-Za-z.-]*)?$ ]] || die "'$TAG' is not a release tag like v0.3.31"
[[ "$AMI_ID" =~ ^ami-[0-9a-f]{8,17}$ ]] || die "'$AMI_ID' is not an AMI ID"
[[ "$PRODUCT_ID" =~ ^[0-9A-Za-z_-]+$ ]] || die "'$PRODUCT_ID' is not a Marketplace product ID"
case "$INTENT" in
    APPLY | VALIDATE) ;;
    *) die "INTENT must be APPLY or VALIDATE, got '$INTENT'" ;;
esac

# Prints the version to copy the buyer-facing settings from: the newest one that
# has a public AMI delivery option.
newest_public_version() {
    jq -c '
        [ .Versions[] as $version
          | $version.DeliveryOptions[]
          | select(.Type == "AmazonMachineImage" and .Visibility == "Public")
          | . as $option
          | { created: $version.CreationDate,
              title: $version.VersionTitle,
              option: $option,
              source: ($version.Sources[] | select(.Id == $option.SourceId)) } ]
        | sort_by(.created) | last // empty' <<<"$1"
}

# Prints the first title of the form "Dappnode <tag>[ build N]" that is not taken:
# titles are unique within a product, and a release can be built more than once.
free_version_title() {
    local product="$1" base="Dappnode ${TAG}" title build=1
    title="$base"
    while jq -e --arg title "$title" 'any(.Versions[]; .VersionTitle == $title)' <<<"$product" >/dev/null; do
        build=$((build + 1))
        title="${base} build ${build}"
    done
    echo "$title"
}

# Prints the Details of the AddDeliveryOptions change.
version_details() {
    local template="$1" title="$2"
    jq -cn --argjson template "$template" --arg title "$title" --arg ami "$AMI_ID" \
        --arg role "$ACCESS_ROLE_ARN" \
        --arg notes "Dappnode ${TAG}. Release notes: https://github.com/dappnode/DAppNode/releases/tag/${TAG}" '
        { Version: { VersionTitle: $title, ReleaseNotes: $notes },
          DeliveryOptions: [ { Details: { AmiDeliveryOptionDetails: {
            AmiSource: {
              AmiId: $ami,
              AccessRoleArn: $role,
              UserName: $template.source.OperatingSystem.Username,
              OperatingSystemName: $template.source.OperatingSystem.Name,
              OperatingSystemVersion: $template.source.OperatingSystem.Version,
              ScanningPort: ($template.source.OperatingSystem.ScanningPort // 22) },
            UsageInstructions: $template.option.Instructions.Usage,
            RecommendedInstanceType: $template.option.Recommendations.InstanceType,
            SecurityGroups: [ $template.option.Recommendations.SecurityGroups[]
              | { IpProtocol: .Protocol, FromPort, ToPort, IpRanges: .CidrIps } ] } } } ] }'
}

# Waits for the change set. Returns 0 when it succeeded and 2 when it is still
# running at the deadline; a failed one ends the script.
wait_for_change_set() {
    local id="$1" deadline change_set status last=""
    deadline=$(($(date +%s) + TIMEOUT_MINUTES * 60))
    while true; do
        change_set="$(catalog describe-change-set --change-set-id "$id" --output json)" ||
            die "cannot read Marketplace change set ${id}. It keeps running in AWS; its result is in the Marketplace Management Portal, under Requests."
        status="$(jq -r '.Status' <<<"$change_set")"
        if [ "$status" != "$last" ]; then
            log "Change set is ${status}"
            last="$status"
        fi
        case "$status" in
            SUCCEEDED) return 0 ;;
            FAILED | CANCELLED)
                jq -r '.ChangeSet[]?.ErrorDetailList[]? | "\(.ErrorCode): \(.ErrorMessage)"' <<<"$change_set" >&2
                die "Marketplace change set ${id} ended as ${status}: $(jq -r '.FailureDescription // .FailureCode // "no reason given"' <<<"$change_set")"
                ;;
        esac
        [ "$(date +%s)" -lt "$deadline" ] || return 2
        sleep "$POLL_SECONDS"
    done
}

if [ -z "${ACCESS_ROLE_ARN:-}" ]; then
    account_id="$(aws sts get-caller-identity --query Account --output text)"
    ACCESS_ROLE_ARN="arn:aws:iam::${account_id}:role/AWSMarketplaceAssetIngestion"
fi

entity="$(catalog describe-entity --entity-id "$PRODUCT_ID" --output json)"
entity_type="$(jq -r '.EntityType' <<<"$entity")"
[[ "$entity_type" == AmiProduct@* ]] || die "${PRODUCT_ID} is a ${entity_type}, not an AMI product"
product="$(jq -c '.DetailsDocument' <<<"$entity")"
product_title="$(jq -r '.Description.ProductTitle' <<<"$product")"

# Publishing one AMI twice would only mail every subscriber twice.
published_as="$(jq -r --arg ami "$AMI_ID" 'first(.Versions[] | select(any(.Sources[]; .Image == $ami)) | .VersionTitle) // empty' <<<"$product")"
if [ -n "$published_as" ]; then
    log "${AMI_ID} is already version '${published_as}' of '${product_title}'. Nothing to do."
    summary "## AWS Marketplace" "" "\`${AMI_ID}\` is already version **${published_as}** of **${product_title}**. Nothing was changed."
    exit 0
fi

template="$(newest_public_version "$product")"
[ -n "$template" ] || die "'${product_title}' has no public AMI version to copy the usage instructions from. Publish one by hand first."
title="$(free_version_title "$product")"
details="$(version_details "$template" "$title")"
log "Adding ${AMI_ID} to '${product_title}' as version '${title}', with the settings of version '$(jq -r '.title' <<<"$template")' (${INTENT})"

change_set="$(jq -cn --arg type "$entity_type" --arg id "$PRODUCT_ID" --argjson details "$details" \
    '[{ ChangeType: "AddDeliveryOptions", Entity: { Type: $type, Identifier: $id }, DetailsDocument: $details }]')"
change_set_id="$(catalog start-change-set --change-set "$change_set" --change-set-name "$title" \
    --intent "$INTENT" --query ChangeSetId --output text)" ||
    die "Marketplace did not take the change set, see the error above. Nothing was published."
log "Started change set ${change_set_id}"
output change_set_id "$change_set_id"

result=0
wait_for_change_set "$change_set_id" || result=$?

if [ "$result" -eq 2 ]; then
    echo "::warning::Marketplace is still processing change set ${change_set_id} after ${TIMEOUT_MINUTES} minutes. It keeps running in AWS; its result is in the Marketplace Management Portal, under Requests."
    summary "## AWS Marketplace" "" \
        "AWS is still processing version **${title}** of **${product_title}** (\`${AMI_ID}\`, change set \`${change_set_id}\`). Its result is in the Marketplace Management Portal, under Requests."
elif [ "$INTENT" = "VALIDATE" ]; then
    log "AWS accepted the request. Nothing was published."
    summary "## AWS Marketplace" "" \
        "AWS accepted \`${AMI_ID}\` as version **${title}** of **${product_title}** in a validation run (change set \`${change_set_id}\`). Nothing was published."
else
    log "Published ${AMI_ID} as version '${title}' of '${product_title}'"
    summary "## AWS Marketplace" "" \
        "\`${AMI_ID}\` is now version **${title}** of **${product_title}** (change set \`${change_set_id}\`)."
fi
