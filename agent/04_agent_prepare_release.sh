#!/usr/bin/env bash
set -euxo pipefail

SCRIPTDIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )/.." && pwd )"

LOGDIR="${SCRIPTDIR}/logs"
source "$SCRIPTDIR/logging.sh"
source "$SCRIPTDIR/common.sh"
source "$SCRIPTDIR/network.sh"
source "$SCRIPTDIR/utils.sh"
source "$SCRIPTDIR/validation.sh"
source "$SCRIPTDIR/agent/common.sh"
source "$SCRIPTDIR/ocp_install_env.sh"
source "$SCRIPTDIR/oc_mirror.sh"

# Function definitions

# Ensure that custom release images are published to the local registry only.
function validate_local_release_destination() {
    local registry="${LOCAL_REGISTRY_DNS_NAME}:${LOCAL_REGISTRY_PORT}"

    if [[ "${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE%%/*}" != "${registry}" ]]; then
        echo "OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE must reference the local registry: ${registry}" >&2
        exit 1
    fi
}

# Build and push custom component images to the local registry.
# Return the overrides as an array of component=pullspec entries.
#
# To replace an image entry in the openshift release image, set <ENTRYNAME>_LOCAL_REPO so that:
# - ENTRYNAME matches an uppercase version of the name in the release image with "-" converted to "_"
# - The var value must point to an already locally cloned repo
#
# To specify a custom Dockerfile set <ENTRYNAME>_DOCKERFILE, as a relative path of the Dockerfile
# within the configured repo
#
# To specify a custom image name, set <ENTRYNAME>_IMAGE with the required image name
#
# For example, to use a custom installer and assisted-service image:
# export INSTALLER_LOCAL_REPO=~/go/src/github.com/openshift/installer
# export INSTALLER_DOCKERFILE=images/installer/Dockerfile.ci
# export ASSISTED_SERVICE_LOCAL_REPO=~/git/assisted-service
# export ASSISTED_SERVICE_DOCKERFILE=Dockerfile.assisted-service.ocp
# export ASSISTED_SERVICE_IMAGE=agent-installer-api-server
function build_local_images() {
    local -n result=$1

    local IMAGE_VAR IMAGE_REPO
    local IMAGE_DOCKERFILE_NAME IMAGE_DOCKERFILE
    local IMAGE_BUILD_ARG_VALUE IMAGE_BUILD_ARG
    local FINAL_IMAGE_NAME FINAL_IMAGE
    local NEWIMAGE NEWIMAGE_DIGEST NEWIMAGE_WITH_DIGEST
    local -a BUILD_ARGS

    result=()

    for IMAGE_VAR in $REPO_OVERRIDES; do
        IMAGE_REPO="${!IMAGE_VAR}"

        if [[ ! -d "${IMAGE_REPO}" ]]; then
            echo "The specified local repo ${IMAGE_VAR}=${IMAGE_REPO} does not exist" >&2
            return 1
        fi

        NEWIMAGE="${LOCAL_REGISTRY_DNS_NAME}:${LOCAL_REGISTRY_PORT}/localimages/$(basename "${IMAGE_REPO}"):latest"

        # Some repos need to build with a non-default Dockerfile name
        IMAGE_DOCKERFILE_NAME=${IMAGE_VAR/_LOCAL_REPO}_DOCKERFILE
        IMAGE_DOCKERFILE=${!IMAGE_DOCKERFILE_NAME:-}

        if [[ -z "${IMAGE_DOCKERFILE}" ]]; then
            for IMAGE_DOCKERFILE in Dockerfile.ocp Dockerfile; do
                if [[ -f "${IMAGE_REPO}/${IMAGE_DOCKERFILE}" ]]; then
                    break
                fi
            done
        fi

        # Resolve the Dockerfile path
        if [[ "${IMAGE_DOCKERFILE}" != /* ]]; then
            IMAGE_DOCKERFILE="${IMAGE_REPO}/${IMAGE_DOCKERFILE}"
        fi

        if [[ ! -f "${IMAGE_DOCKERFILE}" ]]; then
            echo "Dockerfile ${IMAGE_DOCKERFILE} does not exist" >&2
            return 1
        fi

        # Manage an additional build arg
        IMAGE_BUILD_ARG_VALUE=${IMAGE_VAR/_LOCAL_REPO}_BUILD_ARG
        IMAGE_BUILD_ARG=${!IMAGE_BUILD_ARG_VALUE:-}

        BUILD_ARGS=()
        if [[ -n "${IMAGE_BUILD_ARG}" ]]; then
            BUILD_ARGS+=(--build-arg "${IMAGE_BUILD_ARG}")
        fi

        sudo podman build \
            --network host \
            --authfile "${PULL_SECRET_FILE}" \
            -t "${NEWIMAGE}" \
            -f "${IMAGE_DOCKERFILE}" \
            "${BUILD_ARGS[@]}" \
            "${IMAGE_REPO}"

        sudo podman push \
            --tls-verify=false \
            --authfile "${PULL_SECRET_FILE}" \
            "${NEWIMAGE}"

        # Use a digest reference so that IDMS mirror rules apply
        NEWIMAGE_DIGEST=$(sudo skopeo inspect \
            --format '{{.Digest}}' \
            --tls-verify=false \
            --authfile "${PULL_SECRET_FILE}" \
            "docker://${NEWIMAGE}")

        NEWIMAGE_WITH_DIGEST="${NEWIMAGE%:*}@${NEWIMAGE_DIGEST}"

        # Resolve the component name in the release payload
        FINAL_IMAGE_NAME=${IMAGE_VAR/_LOCAL_REPO}_IMAGE
        FINAL_IMAGE=${!FINAL_IMAGE_NAME:-}

        if [[ -z "${FINAL_IMAGE}" ]]; then
            FINAL_IMAGE=$(echo "${IMAGE_VAR/_LOCAL_REPO}" |
                tr '[:upper:]_' '[:lower:]-')
        fi

        result+=("${FINAL_IMAGE}=${NEWIMAGE_WITH_DIGEST}")
    done
}

# Build a custom release payload by replacing image references in the
# original release manifests using a dynamically generated Dockerfile.
# This method requires the original release images to be mirrored
# to the local registry beforehand.
function build_local_release() {
    # Sanity checks
    if [[ -z "${MIRROR_IMAGES}" || "${MIRROR_IMAGES,,}" == "false" ]]; then
        echo "Please set MIRROR_IMAGES to rebuild a local release"
        exit 1
    fi

    validate_local_release_destination

    # Build new images
    local -a overrides=()
    build_local_images overrides

    # Prepare new release
    DOCKERFILE=$(mktemp --tmpdir "release-update--XXXXXXXXXX")
    _tmpfiles="$_tmpfiles $DOCKERFILE"
    echo "FROM $OPENSHIFT_RELEASE_IMAGE" > "$DOCKERFILE"

    local override FINAL_IMAGE NEWIMAGE_WITH_DIGEST OLDIMAGE

    for override in "${overrides[@]}"; do
        FINAL_IMAGE="${override%%=*}"
        NEWIMAGE_WITH_DIGEST="${override#*=}"

        OLDIMAGE=$(sudo podman run --rm --authfile "$PULL_SECRET_FILE" "$OPENSHIFT_RELEASE_IMAGE" image "$FINAL_IMAGE")
        echo "RUN sed -i 's%$OLDIMAGE%${NEWIMAGE_WITH_DIGEST}%g' /release-manifests/*" >> "$DOCKERFILE"
    done

    # Publish the new release in the local registry
    if [[ ! -z "${MIRROR_IMAGES}" && "${MIRROR_IMAGES,,}" != "false" ]]; then
        sudo podman image build --authfile "$PULL_SECRET_FILE" -t "$OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE" -f "$DOCKERFILE"
        sudo podman push --tls-verify=false --authfile "$PULL_SECRET_FILE" "$OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE" "$OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE"
    fi
}

# Work around a limitation in "oc adm release new" when the CVO
# image is referenced by a manifest list rather than by the
# architecture-specific image manifest.
# Preserve the base image used to build the original release.
function resolve_release_base_image() {
    local cvo_image base_digest

    cvo_image=$(oc adm release info \
        --registry-config "${PULL_SECRET_FILE}" \
        --image-for=cluster-version-operator \
        "${OPENSHIFT_RELEASE_IMAGE}")

    base_digest=$(skopeo inspect \
        --no-tags \
        --authfile "${PULL_SECRET_FILE}" \
        "docker://${OPENSHIFT_RELEASE_IMAGE}" |
        jq -er '.Labels["io.openshift.release.base-image-digest"]')

    echo "${cvo_image%@*}@${base_digest}"
}

# Build a custom release payload using "oc adm release new", without
# requiring a full release mirror.
# Only custom component images and the resulting release image are pushed
# to the local registry. Unmodified components retain their original
# image references.
function build_local_release_with_oc() {
    validate_local_release_destination

    # Build new images
    local -a overrides=()
    build_local_images overrides

    # Resolve the base image of the release
    local base_image
    base_image=$(resolve_release_base_image)

    # Assemble and publish the new release in the local registry
    oc adm release new \
        --registry-config "${PULL_SECRET_FILE}" \
        --from-release "${OPENSHIFT_RELEASE_IMAGE}" \
        --to-image-base "${base_image}" \
        --to-image "${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}" \
        "${overrides[@]}"
}


# Main execution

early_deploy_validation
write_pull_secret

# Release mirroring could be required by the subsequent steps
# even if the current one will be skipped
if is_mirroring && [[ -n "${OPENSHIFT_ADDITIONAL_RELEASE_IMAGES//[[:space:]]/}" ]] && [[ "${AGENT_E2E_TEST_BOOT_MODE}" == "ISO_NO_REGISTRY" ]]; then
   error "OPENSHIFT_ADDITIONAL_RELEASE_IMAGES is not supported with AGENT_E2E_TEST_BOOT_MODE=ISO_NO_REGISTRY."
   error "The generated mirror sets would point at a registry that does not exist in the installed cluster."
   exit 1
fi

if [[ "${MIRROR_IMAGES}" == "true" ]]; then
   setup_release_mirror
fi

# Additional release payloads are always mirrored with oc-mirror, independently
# of MIRROR_COMMAND. The mirror sets oc-mirror generates for them are installed
# by the agent installer from EXTRA_MANIFESTS_PATH. This runs outside the
# mirroring branch so that clearing the variable also withdraws the mirror rules
# an earlier run generated.
mirror_additional_release_images "${EXTRA_MANIFESTS_PATH}" || exit 1

REPO_OVERRIDES=$(get_repo_overrides)
export REPO_OVERRIDES

# Skip the step in case of no overrides
if [[ -n "${REPO_OVERRIDES}" ]] ; then
    case "${CUSTOM_PAYLOAD_BUILD_METHOD}" in
        oc-adm)
            build_local_release_with_oc
            ;;
        manual)
            build_local_release
            ;;
        *)
            echo "Unsupported CUSTOM_PAYLOAD_BUILD_METHOD: ${CUSTOM_PAYLOAD_BUILD_METHOD}" >&2
            exit 1
            ;;
    esac

    # Extract openshift-install from the newly built release image, in case it was updated
    extract_command "${OPENSHIFT_INSTALLER_CMD}" "${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}" "${OCP_DIR}"
fi