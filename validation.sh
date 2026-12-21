#!/bin/bash

set -o pipefail

# Perform some validation steps that we always want done.
function early_either_validation() {
    if [ "$USER" != "root" ] && [ "${XDG_RUNTIME_DIR:-}" == "/run/user/0" ] ; then
        error "Please use a non-root user, WITH a login shell (e.g. su - USER)"
        exit 1
    fi

    # Check if sudo privileges without password
    if ! sudo -n uptime &> /dev/null ; then
        error "sudo without password is required"
        exit 1
    fi

    # Check OS
    if [[ ! $(awk -F= '/^ID=/ { print $2 }' /etc/os-release | tr -d '"') =~ ^(centos|rhel|almalinux|rocky)$ ]]; then
        error "Unsupported OS"
        exit 1
    fi

    # Check CentOS/RHEL version (el8 is no longer supported due to glibc requirements for oc CLI)
    VER=$(awk -F= '/^VERSION_ID=/ { print $2 }' /etc/os-release | tr -d '"' | cut -f1 -d'.')
    if [[ ${VER} -lt 9 ]]; then
        error "CentOS 9 or RHEL 9 are required."
        exit 1
    fi

    # Check d_type support
    FSTYPE=$(df "${FILESYSTEM}" --output=fstype | tail -n 1)

    case ${FSTYPE} in
        'ext4'|'btrfs')
        ;;
        'xfs')
            if ! xfs_info "${FILESYSTEM}" | grep -q "ftype=1"; then
                error "XFS filesystem must have ftype set to 1"
                exit 1
            fi
            ;;
        *)
            error "Filesystem not supported"
            exit 1
            ;;
    esac
}

# Perform some validation steps that we only want done when trying to
# build a cluster.
function early_deploy_validation() {

    CHECK_OC_TOOL_PRESENCE=${1:-"false"}

    if [[ "${BOOTSTRAP_IN_PLACE:-false}" == "true" ]] && \
       [[ "${SNO_BIP_SKIP_DNSMASQ:-false}" == "true" ]] && \
       [[ -z "${ADDN_DNS:-}" ]]; then
        error "SNO BiP node-local DNS mode requires ADDN_DNS from the explicit configuration, resolv.conf, or the cached nameserver."
        return 1
    fi

    early_either_validation
    early_bgp_vip_validation
    early_external_dns_validation

    if [ ! -s "${PERSONAL_PULL_SECRET}" ] && [ "${OPENSHIFT_RELEASE_TYPE}" != "okd" ]; then
        error "${PERSONAL_PULL_SECRET} is missing or empty"
        if [ -n "${PULL_SECRET:-}" ]; then
            error "It looks like you are using the old PULL_SECRET variable."
            error "Please write the contents of that variable to ${PERSONAL_PULL_SECRET} and try again."
            error "Refer to https://github.com/openshift-metal3/dev-scripts#configuration for details."
        else
            error "Get a valid pull secret (json string) from https://cloud.redhat.com/openshift/install/pull-secret"
        fi
        exit 1
    fi

    if [ "${OPENSHIFT_CI}" != "true" ] && [ ${#CI_TOKEN} = 0 ] && [ "${OPENSHIFT_RELEASE_TYPE}" != "okd" ]; then
        error "No valid CI_TOKEN set in ${CONFIG}"
        if [ -n "${PULL_SECRET:-}" ]; then
            error "It looks like you are using the old PULL_SECRET variable."
        fi
        error "Please login to https://console-openshift-console.apps.ci.l2s4.p1.openshiftapps.com/ and copy the token from the login command from the menu in the top right corner to set CI_TOKEN."
        error "Refer to https://github.com/openshift-metal3/dev-scripts#configuration for details."
        exit 1
    fi

    LOGIN_CHECK="true"
    if [ "${CHECK_OC_TOOL_PRESENCE}" == "true" ] && [ ! -x "$(command -v oc)" ]; then
        LOGIN_CHECK="false"
    fi
    # Verify that the token we have is valid
    if [ ${#CI_TOKEN} != 0 ] && [ ${LOGIN_CHECK} == "true" ]; then
        _test_token=$(mktemp --tmpdir "test-token--XXXXXXXXXX")
        _tmpfiles="$_tmpfiles $_test_token"
        if ! oc login "https://${CI_SERVER}:6443" --kubeconfig="$_test_token" --token="${CI_TOKEN}"; then
            error "Please login to https://console-openshift-console.apps.ci.l2s4.p1.openshiftapps.com/ and copy the token from the login command from the menu in the top right corner to set CI_TOKEN."
            error "Refer to https://github.com/openshift-metal3/dev-scripts#configuration for details."
            exit 1
        fi
    fi
    # CI_REGISTRY_TOKEN defaults to CI_TOKEN when CI_REGISTRY_SERVER is
    # CI_SERVER, so it is only empty when the registry needs a token for a
    # different cluster (e.g. core-ci for quay-proxy). CI and OKD runs never
    # use it (see write_pull_secret).
    if [ "${OPENSHIFT_CI}" != "true" ] && [ ${#CI_REGISTRY_TOKEN} = 0 ] && [ "${OPENSHIFT_RELEASE_TYPE}" != "okd" ]; then
        error "No CI_REGISTRY_TOKEN set in ${CONFIG} (needed to pull from ${CI_REGISTRY})."
        error "Please login to https://${CI_REGISTRY_SERVER/#api./console-openshift-console.apps.}/ and copy the token from the login command to set CI_REGISTRY_TOKEN."
        error "Refer to https://github.com/openshift-metal3/dev-scripts#configuration for details."
        exit 1
    fi
    # Verify the registry token too, unless it is the CI_SERVER/CI_TOKEN pair
    # already checked above.
    if [ "${OPENSHIFT_CI}" != "true" ] && [ "${OPENSHIFT_RELEASE_TYPE}" != "okd" ] && \
       [ ${#CI_REGISTRY_TOKEN} != 0 ] && [ ${LOGIN_CHECK} == "true" ]; then
        # Don't echo the tokens into the logs
        set +x
        if [ "${CI_REGISTRY_SERVER}" != "${CI_SERVER}" ] || [ "${CI_REGISTRY_TOKEN}" != "${CI_TOKEN}" ]; then
            _test_token=$(mktemp --tmpdir "test-token--XXXXXXXXXX")
            _tmpfiles="$_tmpfiles $_test_token"
            if ! oc login "https://${CI_REGISTRY_SERVER}:6443" --kubeconfig="$_test_token" --token="${CI_REGISTRY_TOKEN}" > /dev/null; then
                error "CI_REGISTRY_TOKEN is not valid for ${CI_REGISTRY_SERVER} (needed to pull from ${CI_REGISTRY})."
                error "Please login to https://${CI_REGISTRY_SERVER/#api./console-openshift-console.apps.}/ and copy the token from the login command."
                exit 1
            fi
        fi
        set -x
    fi
}

function early_bgp_vip_validation() {
    if [[ "${BGP_VIP_MANAGEMENT:-false}" != "true" ]]; then
        return 0
    fi
    if [[ "${ENABLE_BGP_TOR:-false}" != "true" ]]; then
        error "BGP_VIP_MANAGEMENT needs a BGP peer for the cluster to talk to; set ENABLE_BGP_TOR=true"
        exit 1
    fi
    case "${FEATURE_SET:-}" in
        TechPreviewNoUpgrade|DevPreviewNoUpgrade|CustomNoUpgrade)
            ;;
        *)
            error "BGP_VIP_MANAGEMENT requires the BGPBasedVIPManagement feature gate; set FEATURE_SET=TechPreviewNoUpgrade or DevPreviewNoUpgrade (or CustomNoUpgrade with the gate enabled)"
            exit 1
            ;;
    esac
}

function early_external_dns_validation() {
    if [ -z "$EXTERNAL_DNS" ]; then
        return 0
    fi
    if [[ "${AGENT_INSTALL:-false}" == "true" ]]; then
        echo "WARNING: EXTERNAL_DNS is not supported on agent-based installs (dnsRecordsType is only rendered for the classic baremetal install-config); ignoring EXTERNAL_DNS."
        return 0
    fi
    if [ -z "$EXTERNAL_LOADBALANCER" ]; then
        error "EXTERNAL_DNS requires EXTERNAL_LOADBALANCER to be set as well"
        exit 1
    fi
    if [[ "${BOOTSTRAP_IN_PLACE:-false}" == "true" ]]; then
        error "EXTERNAL_DNS is not supported with BOOTSTRAP_IN_PLACE; dnsRecordsType is only rendered for the baremetal platform, not platform: none"
        exit 1
    fi
    case "${FEATURE_SET:-}" in
        TechPreviewNoUpgrade|DevPreviewNoUpgrade|CustomNoUpgrade)
            ;;
        *)
            error "EXTERNAL_DNS requires the OnPremDNSRecords feature gate; set FEATURE_SET=TechPreviewNoUpgrade or DevPreviewNoUpgrade (or CustomNoUpgrade with the gate enabled)"
            exit 1
            ;;
    esac
}

# Perform validation steps that we only want done when trying to clean
# up.
function early_cleanup_validation() {
    early_either_validation
}
