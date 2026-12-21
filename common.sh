#!/bin/bash

shopt -s nocasematch
export PATH="/usr/local/go/bin:$HOME/.local/bin:$PATH"

# Set a PS4 value which logs the script name and line #.
export PS4='+(${BASH_SOURCE}:${LINENO}): ${FUNCNAME[0]:+${FUNCNAME[0]}(): }'

if command -v go &>/dev/null; then
    eval "$(go env)"
    export PATH="${GOPATH}/bin:$PATH"
fi

# Ensure if a go program crashes we get a coredump
#
# To get the dump, use coredumpctl:
#   coredumpctl -o oc.coredump dump /usr/local/bin/oc
#
export GOTRACEBACK=crash

# Do not use pigz due to race condition in vendored docker code
# that oc uses.
# See: https://github.com/openshift/oc/issues/58,
#      https://github.com/moby/moby/issues/39859
export MOBY_DISABLE_PIGZ=true

SCRIPTDIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
USER=$(whoami)
GROUP=$(id -gn)

function error () {
    # shellcheck disable=SC2068
    echo $@ 1>&2
}

is_lower_version () {
  if [[ $(echo "$1 $2" | tr " " "\n" | sort -V | head -n1) != "$2" ]]; then
    return 0
  else
    return 1
  fi
}

XDG_CONFIG_HOME=${XDG_CONFIG_HOME:-$(systemd-path user-configuration)}

# Get variables from the config file
if [ -z "${CONFIG:-}" ]; then
    # See if there's a config_$USER.sh in the SCRIPTDIR
    if [ -f "${SCRIPTDIR}/config_${USER}.sh" ]; then
        echo "Using CONFIG ${SCRIPTDIR}/config_${USER}.sh" 1>&2
        CONFIG="${SCRIPTDIR}/config_${USER}.sh"
    elif [[ -f "${XDG_CONFIG_HOME}/dev-scripts/config" ]]; then
        echo "Using CONFIG ${XDG_CONFIG_HOME}/dev-scripts/config" 1>&2
        CONFIG="${XDG_CONFIG_HOME}/dev-scripts/config"
    else
        error "Please run with a configuration environment set."
        error "eg CONFIG=config_example.sh ./01_all_in_one.sh"
        exit 1
    fi
fi
# shellcheck source=/dev/null
source "$CONFIG"

export CLUSTER_NAME=${CLUSTER_NAME:-ostest}

export PROVISIONING_NETWORK_PROFILE=${PROVISIONING_NETWORK_PROFILE:-"Managed"}

# Network interface names can only be 15 characters long, so
# abbreviate provisioning and baremetal and add them as suffixes to
# the cluster name.
export PROVISIONING_NETWORK_NAME=${PROVISIONING_NETWORK_NAME:-${CLUSTER_NAME}pr}
export BAREMETAL_NETWORK_NAME=${BAREMETAL_NETWORK_NAME:-${CLUSTER_NAME}bm}

export BASE_DOMAIN=${BASE_DOMAIN:-test.metalkube.org}
export CLUSTER_DOMAIN="${CLUSTER_NAME}.${BASE_DOMAIN}"
export SSH_PUB_KEY="${SSH_PUB_KEY:-$(cat "$HOME/.ssh/id_rsa.pub")}"

# mirror images for installation in restricted network
export MIRROR_IMAGES=${MIRROR_IMAGES:-}

is_mirroring () {
  if [[ ! -z "${MIRROR_IMAGES}" && "${MIRROR_IMAGES,,}" != "false" ]]; then
    return 0
  fi
  return 1
}

# identify the command used to mirror images, either 'oc-adm' or 'oc-mirror'
export MIRROR_COMMAND=${MIRROR_COMMAND:-oc-adm}

# Space separated list of additional OpenShift release payloads to mirror into
# the local registry, in addition to OPENSHIFT_RELEASE_IMAGE. They are mirrored
# with oc-mirror, whatever MIRROR_COMMAND is set to, and the generated
# ImageDigestMirrorSet/ImageTagMirrorSet objects are installed as cluster
# manifests. A non-empty list with mirroring disabled is ignored with a warning,
# and an empty or unset list always withdraws the mirror rules that an earlier
# run installed. Mirroring being disabled withdraws them too.
export OPENSHIFT_ADDITIONAL_RELEASE_IMAGES=${OPENSHIFT_ADDITIONAL_RELEASE_IMAGES:-}

# mirror images for installation in restricted network
export OC_MIRROR_TO_FILE=${OC_MIRROR_TO_FILE:-}

# file containing auths for oc-mirror
export DOCKER_CONFIG_FILE=${DOCKER_CONFIG_FILE:-$HOME/.docker/config.json}

# identify the approach to build the custom OCP payload, either 'manual' or 'oc-adm'
export CUSTOM_PAYLOAD_BUILD_METHOD=${CUSTOM_PAYLOAD_BUILD_METHOD:-manual}

# Setup up a local proxy for installation
export INSTALLER_PROXY=${INSTALLER_PROXY:-}
export INSTALLER_PROXY_PORT=${INSTALLER_PROXY_PORT:-8215}

# Hypervisor details
export REMOTE_LIBVIRT=${REMOTE_LIBVIRT:-0}
export PROVISIONING_HOST_USER=${PROVISIONING_HOST_USER:-$USER}

# The dev-scripts working directory
export WORKING_DIR=${WORKING_DIR:-"/opt/dev-scripts"}
OCP_DIR=${OCP_DIR:-ocp/${CLUSTER_NAME}}

# The DNS name for the registry that this cluster should use.
export LOCAL_REGISTRY_DNS_NAME=${LOCAL_REGISTRY_DNS_NAME:-"virthost.${CLUSTER_NAME}.${BASE_DOMAIN}"}
# All DNS names for the registry, to be included in the certificate.
export ALL_REGISTRY_DNS_NAMES=${ALL_REGISTRY_DNS_NAMES:-${LOCAL_REGISTRY_DNS_NAME}}

# variables for local registry configuration
export LOCAL_REGISTRY_PORT=${LOCAL_REGISTRY_PORT:-"5000"}
export REGISTRY_USER=${REGISTRY_USER:-ocp-user}
export REGISTRY_DIR=${REGISTRY_DIR:-$WORKING_DIR/registry}
export REGISTRY_CREDS=${REGISTRY_CREDS:-$HOME/private-mirror-${CLUSTER_NAME}.json}
export REGISTRY_CRT=registry.2.crt
export REGISTRY_BACKEND=${REGISTRY_BACKEND:-"podman"}
REGISTRY_PASS_FILE="${XDG_CONFIG_HOME}/dev-scripts/registry-pass"
mkdir -p "$(dirname "${REGISTRY_PASS_FILE}")"

if [[ -z "${REGISTRY_PASS:-}" ]]; then
    if [[ ! -f "${REGISTRY_PASS_FILE}" ]]; then
        touch "${REGISTRY_PASS_FILE}"
        chmod 0600 "${REGISTRY_PASS_FILE}"
        uuidgen > "${REGISTRY_PASS_FILE}"
    fi
    set +x
    REGISTRY_PASS=$(<"${REGISTRY_PASS_FILE}")
    set -x
fi
export REGISTRY_PASS

# Set this variable to build the installer from source
export KNI_INSTALL_FROM_GIT=${KNI_INSTALL_FROM_GIT:-}

OPENSHIFT_CLIENT_TOOLS_URL=https://mirror.openshift.com/pub/openshift-v4/$(uname -m)/clients/ocp/stable/openshift-client-linux.tar.gz
export OPENSHIFT_CLIENT_TOOLS_URL

# Note: when changing defaults for OPENSHIFT_RELEASE_STREAM, make sure to update
#       doc in config_example.sh
export OPENSHIFT_RELEASE_TYPE=${OPENSHIFT_RELEASE_TYPE:-nightly}
export OPENSHIFT_RELEASE_STREAM=${OPENSHIFT_RELEASE_STREAM:-5.2}
if [[ "$OPENSHIFT_RELEASE_TYPE" == "ga" ]]; then
    if [[ -z "$OPENSHIFT_VERSION" ]]; then
      error "OPENSHIFT_VERSION is required with OPENSHIFT_RELEASE_TYPE=ga"
      exit 1
    fi
    export OPENSHIFT_RELEASE_STREAM=${OPENSHIFT_VERSION%.*}
fi

if [ "${FIPS_MODE:-false}" = "true" ]; then
    if ! [ "${FIPS_VALIDATE:-false}" = "true" ]; then
        export OPENSHIFT_INSTALL_SKIP_HOSTCRYPT_VALIDATION="true"
    fi
fi

# DNS resolution for amd64.ocp.releases.ci.openshift.org fails
# pretty regularly, so try a few times before giving up.
function get_latest_ci_image() {
    # shellcheck disable=SC2034
    for i in {1..3}; do
        if curl -L "https://amd64.ocp.releases.ci.openshift.org/api/v1/releasestream/${OPENSHIFT_RELEASE_STREAM}.0-0.${OPENSHIFT_RELEASE_TYPE}/latest"| grep -oE '(quay-proxy|registry)\.ci\.openshift\.org[^"]+'; then
            return
        fi
        echo "Failed to get CI image" 1>&2
        sleep 2
    done
}

#
# See https://amd64.ocp.releases.ci.openshift.org for release details
#
# if we provide OPENSHIFT_RELEASE_IMAGE, do not curl. This is needed for offline installs
if [ -z "${OPENSHIFT_RELEASE_IMAGE:-}" ]; then
  if [[ "$OPENSHIFT_RELEASE_TYPE" == "ga" ]]; then
    LATEST_CI_IMAGE=$(curl -L "https://mirror.openshift.com/pub/openshift-v4/clients/ocp/${OPENSHIFT_VERSION}/release.txt"  | grep -o 'quay.io/openshift-release-dev/ocp-release[^"]\+')
  else
    LATEST_CI_IMAGE=$(get_latest_ci_image)
    if [ -z "$LATEST_CI_IMAGE" ]; then
      error "No release image found."
      exit 1
    fi
  fi
fi
export OPENSHIFT_RELEASE_IMAGE="${OPENSHIFT_RELEASE_IMAGE:-$LATEST_CI_IMAGE}"
if [[ -n "${GOPATH:-}" ]]; then
    export OPENSHIFT_INSTALL_PATH="${OPENSHIFT_INSTALL_PATH:-$GOPATH/src/github.com/openshift/installer}"
fi

# Override the image to use for installing hive
export HIVE_DEPLOY_IMAGE="${HIVE_DEPLOY_IMAGE:-registry.ci.openshift.org/openshift/hive-v4.0:hive}"

# CI images don't have version numbers
export OPENSHIFT_CI=${OPENSHIFT_CI:-""}
export OPENSHIFT_VERSION=${OPENSHIFT_VERSION:-""}
if [[ -z "$OPENSHIFT_CI" ]]; then
  # shellcheck disable=SC2001
  export OPENSHIFT_VERSION=${OPENSHIFT_VERSION:-$(echo "$OPENSHIFT_RELEASE_IMAGE" | sed "s/.*:\([[:digit:]]\.[[:digit:]]*\).*/\1/")}
fi

# Disable image policy verification for local development
# In CI, this is set via the test configuration (see https://github.com/openshift/installer/pull/10379)
if [ "${OPENSHIFT_CI}" != "true" ] && [ "${OPENSHIFT_RELEASE_TYPE}" = "nightly" ]; then
    export OPENSHIFT_INSTALL_EXPERIMENTAL_DISABLE_IMAGE_POLICY="true"
fi

OPENSHIFT_RELEASE_TAG="${OPENSHIFT_RELEASE_IMAGE##*:}"
export OPENSHIFT_RELEASE_TAG

if [[ -z "$OPENSHIFT_CI" ]]; then
  export BMC_DRIVER=${BMC_DRIVER:-redfish}
else
  export BMC_DRIVER=${BMC_DRIVER:-mixed}
fi

if [[ "$PROVISIONING_NETWORK_PROFILE" == "Disabled" ]]; then
  export BMC_DRIVER="redfish-virtualmedia"
fi

# Both utils.sh and prepare_images.sh use this log file, so set the
# name one time. Users should not override this.
export MIRROR_LOG_FILE=${REGISTRY_DIR}/${CLUSTER_NAME}-image_mirror-${OPENSHIFT_RELEASE_TAG}.log

# Switch Container Images to upstream, Installer defaults these to the openshift version
if [ "${UPSTREAM_IRONIC:-false}" != "false" ] ; then
    export IRONIC_LOCAL_IMAGE=${IRONIC_LOCAL_IMAGE:-"quay.io/metal3-io/ironic:main"}
    export IRONIC_STATIC_IP_MANAGER_LOCAL_IMAGE=${IRONIC_STATIC_IP_MANAGER_LOCAL_IMAGE:-"quay.io/metal3-io/static-ip-manager"}
    export BAREMETAL_OPERATOR_LOCAL_IMAGE=${BAREMETAL_OPERATOR_LOCAL_IMAGE:-"quay.io/metal3-io/baremetal-operator"}
fi

if [ -z "$KNI_INSTALL_FROM_GIT" ]; then
    export OPENSHIFT_INSTALLER=${OPENSHIFT_INSTALLER:-${OCP_DIR}/openshift-install}
 else
    export OPENSHIFT_INSTALLER=${OPENSHIFT_INSTALLER:-$OPENSHIFT_INSTALL_PATH/bin/openshift-install}

    # This is an URI so we can use curl for either the file on GitHub, or locally
    export OPENSHIFT_INSTALLER_MACHINE_OS=${OPENSHIFT_INSTALLER_MACHINE_OS:-file:///$OPENSHIFT_INSTALL_PATH/data/data/rhcos.json}

    # The installer defaults to origin releases when building from source
    export OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE="${OPENSHIFT_RELEASE_IMAGE}"
fi

if env | grep -q "_LOCAL_IMAGE=\|_LOCAL_REPO=" ; then
    export MIRROR_IMAGES=true
fi

export LOCAL_IMAGE_URL_SUFFIX="localimages/local-release-image"

# Set variables
# Additional DNS
ADDN_DNS=${ADDN_DNS:-}
# External interface for routing traffic through the host
EXT_IF=${EXT_IF:-}
# Provisioning interface
PRO_IF=${PRO_IF:-}
# Does libvirt manage the baremetal bridge (including DNS and DHCP)
MANAGE_BR_BRIDGE=${MANAGE_BR_BRIDGE:-y}
# Only manage bridges if is set
MANAGE_PRO_BRIDGE=${MANAGE_PRO_BRIDGE:-y}
MANAGE_INT_BRIDGE=${MANAGE_INT_BRIDGE:-y}
# Internal interface, to bridge virbr0
INT_IF=${INT_IF:-}
#Root disk to deploy coreOS - use /dev/sda on BM
ROOT_DISK_NAME=${ROOT_DISK_NAME-"/dev/sda"}
# Length of DHCP leases
export DHCP_LEASE_EXPIRY=${DHCP_LEASE_EXPIRY:-60}
export LIBVIRT_FIRMWARE=${LIBVIRT_FIRMWARE:-uefi}
export LIBVIRT_VOLUME_POOL=${LIBVIRT_VOLUME_POOL:-oooq_pool}

FILESYSTEM=${FILESYSTEM:="/"}

export NODES_FILE=${NODES_FILE:-"${WORKING_DIR}/${CLUSTER_NAME}/ironic_nodes.json"}
export EXTRA_NODES_FILE=${EXTRA_NODES_FILE:-"${WORKING_DIR}/${CLUSTER_NAME}/extra_ironic_nodes.json"}
export ARM_NODES_FILE=${ARM_NODES_FILE:-"${WORKING_DIR}/${CLUSTER_NAME}/arm_ironic_nodes.json"}
NODES_PLATFORM=${NODES_PLATFORM:-"libvirt"}
BAREMETALHOSTS_FILE=${BAREMETALHOSTS_FILE:-"${OCP_DIR}/baremetalhosts.json"}
EXTRA_BAREMETALHOSTS_FILE=${EXTRA_BAREMETALHOSTS_FILE:-"${OCP_DIR}/extra_baremetalhosts.json"}
EXTRA_ARM_BAREMETALHOSTS_FILE=${EXTRA_ARM_BAREMETALHOSTS_FILE:-"${OCP_DIR}/extra_arm_baremetalhosts.json"}
export BMO_WATCH_ALL_NAMESPACES=${BMO_WATCH_ALL_NAMESPACES:-"false"}

# Optionally set this to a path to use a local dev copy of
# metal3-dev-env, otherwise it's cloned to $WORKING_DIR
export METAL3_DEV_ENV=${METAL3_DEV_ENV:-}
if [ -z "${METAL3_DEV_ENV}" ]; then
  export METAL3_DEV_ENV_PATH="${WORKING_DIR}/metal3-dev-env"
else
  export METAL3_DEV_ENV_PATH="${METAL3_DEV_ENV}"
fi
export VM_SETUP_PATH="${METAL3_DEV_ENV_PATH}/vm-setup"
export CONTAINER_RUNTIME="podman"

export NUM_MASTERS=${NUM_MASTERS:-"3"}
export NUM_WORKERS=${NUM_WORKERS:-"2"}
export NUM_ARBITERS=${NUM_ARBITERS:-"0"}
export NUM_EXTRA_WORKERS=${NUM_EXTRA_WORKERS:-"0"}
export NUM_ARM_WORKERS=${NUM_ARM_WORKERS:-"0"}
export NUM_LANDINGZONE=${NUM_LANDINGZONE:-"0"}
export EXTRA_WORKERS_ONLINE_STATUS=${EXTRA_WORKERS_ONLINE_STATUS:-"true"}
export EXTRA_WORKERS_NAMESPACE=${EXTRA_WORKERS_NAMESPACE:-"openshift-machine-api"}
export VM_EXTRADISKS=${VM_EXTRADISKS:-"false"}
export VM_EXTRADISKS_LIST=${VM_EXTRADISKS_LIST:-"vdb"}
export VM_EXTRADISKS_SIZE=${VM_EXTRADISKS_SIZE:-"8G"}
export MASTER_HOSTNAME_FORMAT=${MASTER_HOSTNAME_FORMAT:-"master-%d"}
export ARBITER_HOSTNAME_FORMAT=${ARBITER_HOSTNAME_FORMAT:-"arbiter-%d"}
export WORKER_HOSTNAME_FORMAT=${WORKER_HOSTNAME_FORMAT:-"worker-%d"}
export EXTRA_WORKER_HOSTNAME_FORMAT=${EXTRA_WORKER_HOSTNAME_FORMAT:-"extraworker-%d"}
export LANDINGZONE_HOSTNAME_FORMAT=${LANDINGZONE_HOSTNAME_FORMAT:-"landingzone-%d"}

export LANDINGZONE_MEMORY=${LANDINGZONE_MEMORY:-8192}
export LANDINGZONE_DISK=${LANDINGZONE_DISK:-60}
export LANDINGZONE_VCPU=${LANDINGZONE_VCPU:-4}

# Ironic vars (Image can be use <NAME>_LOCAL_IMAGE to override)
export IRONIC_IMAGE=${IRONIC_IMAGE:-"quay.io/metal3-io/ironic:main"}
export IRONIC_DATA_DIR="${WORKING_DIR}/ironic"
export IRONIC_IMAGES_DIR="${IRONIC_DATA_DIR}/html/images"

# VBMC and Redfish images
export VBMC_IMAGE=${VBMC_IMAGE:-"quay.io/metal3-io/vbmc"}
export SUSHY_TOOLS_IMAGE=${SUSHY_TOOLS_IMAGE:-"quay.io/metal3-io/sushy-tools"}
export VBMC_BASE_PORT=${VBMC_BASE_PORT:-"6230"}
export VBMC_MAX_PORT=$((VBMC_BASE_PORT + NUM_MASTERS + NUM_ARBITERS + NUM_WORKERS + NUM_EXTRA_WORKERS + NUM_ARM_WORKERS + NUM_LANDINGZONE - 1))
export REDFISH_EMULATOR_IGNORE_BOOT_DEVICE="${REDFISH_EMULATOR_IGNORE_BOOT_DEVICE:-False}"

# Which docker registry image should we use?
export DOCKER_REGISTRY_IMAGE=${DOCKER_REGISTRY_IMAGE:-"quay.io/libpod/registry:2.8"}

# haproxy image for the external load balancer (EXTERNAL_LOADBALANCER / agent UserManaged LB)
export EXTLB_HAPROXY_IMAGE=${EXTLB_HAPROXY_IMAGE:-"quay.io/openshift/origin-haproxy-router@sha256:e7768fb68a40c9465c8bf7da13aca3b3250d456fdcb84ef2725caa3ade58cbc6"}

export KUBECONFIG="${SCRIPTDIR}/ocp/$CLUSTER_NAME/auth/kubeconfig"

# Use a cloudy ssh that doesn't do Host Key checking
export SSH="ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5"

# Verify requisites/permissions
# Connect to system libvirt
export LIBVIRT_DEFAULT_URI=qemu:///system

export PULL_SECRET_FILE=${PULL_SECRET_FILE:-$WORKING_DIR/pull_secret.json}

# Ensure a few variables are set, even if empty, to avoid undefined
# variable errors in the next 2 checks.
set +x
export CI_TOKEN=${CI_TOKEN:-}
set -x
export CI_SERVER=${CI_SERVER:-api.ci.l2s4.p1.openshiftapps.com}
export CI_REGISTRY=${CI_REGISTRY:-quay-proxy.ci.openshift.org}
# The cluster that grants pull access to CI_REGISTRY, and a token for it.
# quay-proxy authenticates against core-ci; any other registry (e.g.
# registry.ci.openshift.org) is assumed to be backed by CI_SERVER.
if [[ "${CI_REGISTRY}" == "quay-proxy.ci.openshift.org" ]]; then
    export CI_REGISTRY_SERVER=${CI_REGISTRY_SERVER:-api.master.ci.devcluster.openshift.com}
else
    export CI_REGISTRY_SERVER=${CI_REGISTRY_SERVER:-${CI_SERVER}}
fi
set +x
if [[ "${CI_REGISTRY_SERVER}" == "${CI_SERVER}" ]]; then
    export CI_REGISTRY_TOKEN=${CI_REGISTRY_TOKEN:-${CI_TOKEN}}
else
    export CI_REGISTRY_TOKEN=${CI_REGISTRY_TOKEN:-}
fi
set -x
export PERSONAL_PULL_SECRET=${PERSONAL_PULL_SECRET:-$SCRIPTDIR/pull_secret.json}

# Ensure working dir is always different than script dir. If not, some
# files may get overriden during deployment process.
if [ "$(realpath "${WORKING_DIR}")" == "$(realpath "${SCRIPTDIR}")" ]; then
  error "WORKING_DIR must not be the same as SCRIPTDIR, i.e. $(realpath "${WORKING_DIR}")"
  error "is used for both. Please change one of them to another directory."
  error "WORKING_DIR will be created automatically if it does not exist."
  exit 1
fi

if [ ! -d "$WORKING_DIR" ]; then
  error "Creating Working Dir"
  sudo mkdir -p "$WORKING_DIR"
  sudo chown "${USER}:${GROUP}" "$WORKING_DIR"
  chmod 755 "$WORKING_DIR"
fi

mkdir -p "$WORKING_DIR/$CLUSTER_NAME"

if [ ! -d "$IRONIC_IMAGES_DIR" ]; then
  error "Creating Ironic Images Dir"
  sudo mkdir -p "$IRONIC_IMAGES_DIR"
fi

if [[ ${NUM_ARBITERS} -gt 1 ]]; then
  error "Creating a cluster with more than 1 arbiter is currently not supported"
  exit 1
fi

if [[ ${NUM_ARBITERS} -eq 1 ]] && [[ ${NUM_MASTERS} -ne 2 ]]; then
  error "Creating a cluster with 1 arbiter and ${NUM_MASTERS} masters is not supported, please use 2 masters"
  exit 1
fi

# Previously the directory was owned by root, we need to alter
# permissions to be owned by the user running dev-scripts.
if [ ! -f "$IRONIC_IMAGES_DIR/.permissions" ]; then
  error "Resetting permissions on Ironic Images Dir..."
  sudo chown -R "${USER}:${GROUP}" "$IRONIC_DATA_DIR"
  sudo find "$IRONIC_DATA_DIR" -type d -print0 | xargs -0 chmod 755
  sudo chmod -R +r "$IRONIC_DATA_DIR"
  touch "$IRONIC_IMAGES_DIR/.permissions"
fi

# NOTE(dtantsur): dev-scripts uses ipcalc before 01_install_requirements.sh
# runs, both here and in network.sh.
if ! command -v ipcalc > /dev/null; then
    sudo dnf install ipcalc -y \
        --setopt install_weak_deps=false \
        --setopt fastestmirror=1
fi

# NOTE(dtantsur): NetworkManager is very keen on nuking any existing DNS
# configuration, even if it does not have any configuration itself. Detect and
# cache ADDN_DNS for later use.
if [[ -z "${ADDN_DNS}" ]]; then
    # Current information from resolv.conf takes priority.
    for addr in $(awk '/nameserver/ { print $2; }' /etc/resolv.conf); do
        if ! [[ "$(ipcalc --addrspace ${addr})" =~ Loopback ]]; then
            ADDN_DNS="${addr}"
            echo "${ADDN_DNS}" > "${WORKING_DIR}/nameserver"
            break
        fi
    done

    # If nothing in resolv.conf, check the cache from a previous run.
    if [[ -z "${ADDN_DNS}" ]] && [[ -f "${WORKING_DIR}/nameserver" ]]; then
        ADDN_DNS=$(<"${WORKING_DIR}/nameserver")
    fi
fi

# Defaults the variable to enable testing a custom machine-api-operator image
export TEST_CUSTOM_MAO=${TEST_CUSTOM_MAO:-false}

# Set to configure bootstrap VM baremetal network with static IP
# (Currently this just expects a non-empty value, the IP is fixed to .9)
export ENABLE_BOOTSTRAP_STATIC_IP=${ENABLE_BOOTSTRAP_STATIC_IP:-}

export EXTERNAL_LOADBALANCER=${EXTERNAL_LOADBALANCER:-}

if [ -n "$EXTERNAL_LOADBALANCER" ] && [ -z "$ENABLE_BOOTSTRAP_STATIC_IP" ]; then
  error "EXTERNAL_LOADBALANCER requires ENABLE_BOOTSTRAP_STATIC_IP to be set as well"
  exit 1
fi

export EXTERNAL_DNS=${EXTERNAL_DNS:-}

# shellcheck disable=SC1091
source /etc/os-release
export DISTRO="${ID}${VERSION_ID%.*}"

export ENABLE_LOCAL_REGISTRY=${ENABLE_LOCAL_REGISTRY:-}

# Helper variable for TNF, normally not meant to be configurable by user.
# When two node fencing is detected we set this variable because the installer
# validation will fail if fencing credentials are not present when two masters
# and no arbiter are set.
# Skip on agent scenarios to avoid accidental overrides.
export ENABLE_TWO_NODE_FENCING=${ENABLE_TWO_NODE_FENCING:-false}
if [[ -z ${AGENT_E2E_TEST_SCENARIO:-} ]] && [[ ${NUM_ARBITERS} -eq 0 ]] && [[ ${NUM_MASTERS} -eq 2 ]]; then
  export ENABLE_TWO_NODE_FENCING="true"
fi

# Controls whether fencing credentials use "hostname" or "macAddress" to identify nodes
export FENCING_CREDENTIAL_IDENTIFIER=${FENCING_CREDENTIAL_IDENTIFIER:-hostname}

if [[ "${FENCING_CREDENTIAL_IDENTIFIER}" != "hostname" ]] && [[ "${FENCING_CREDENTIAL_IDENTIFIER}" != "macAddress" ]]; then
  printf "FENCING_CREDENTIAL_IDENTIFIER must be 'hostname' or 'macAddress', got '%s'\n" "${FENCING_CREDENTIAL_IDENTIFIER}"
  exit 1
fi

# Only redfish BMC driver is supported for two node fencing
if [[ "${BMC_DRIVER}" != "redfish" ]] && [[ "${ENABLE_TWO_NODE_FENCING:-}" == "true" ]]; then
  printf "Only redfish BMC driver is supported for Two Node Fencing deployments: BMC_DRIVER=%s, ENABLE_TWO_NODE_FENCING=%s" "${BMC_DRIVER}" "${ENABLE_TWO_NODE_FENCING}"
  exit 1
fi

# Bootstrap-in-Place (BiP) for Single Node OpenShift
export BOOTSTRAP_IN_PLACE=${BOOTSTRAP_IN_PLACE:-false}
export SNO_INSTALLATION_DISK=${SNO_INSTALLATION_DISK:-/dev/sda}
export SNO_BIP_SKIP_DNSMASQ=${SNO_BIP_SKIP_DNSMASQ:-false}

if [[ "${BOOTSTRAP_IN_PLACE}" == "true" ]]; then
  if [[ ${NUM_MASTERS} -ne 1 ]] || [[ ${NUM_WORKERS} -ne 0 ]]; then
    echo "BOOTSTRAP_IN_PLACE requires NUM_MASTERS=1 and NUM_WORKERS=0 (SNO configuration)."
    exit 1
  fi
  export MASTER_VCPU=${MASTER_VCPU:-16}
  export MASTER_DISK=${MASTER_DISK:-120}
  export MASTER_MEMORY=${MASTER_MEMORY:-32768}
  export NETWORK_TYPE="OVNKubernetes"
fi

# Defaults the DISABLE_MULTICAST variable
export DISABLE_MULTICAST=${DISABLE_MULTICAST:-false}

# Defaults the AGENT_WAIT_FOR_INSTALL_COMPLETE variable
export AGENT_WAIT_FOR_INSTALL_COMPLETE=${AGENT_WAIT_FOR_INSTALL_COMPLETE:-true}

# Agent specific configuration

function invalidAgentValue() {
  printf "Found invalid value \"%s\" for AGENT_E2E_TEST_SCENARIO. Supported values: 'COMPACT_IPXX', 'HA_IPXX', 'SNO_IPXX', 'TNA_IPXX', 'CP2DUAL1_IPXX', '4CONTROL_IPXX', or '5CONTROL_IPXX', where XX is 'V4', 'V6', or 'V4V6'" "${AGENT_E2E_TEST_SCENARIO}"
  exit 1
}

# Agent test scenario
export AGENT_E2E_TEST_SCENARIO=${AGENT_E2E_TEST_SCENARIO:-}
export NETWORKING_MODE=${NETWORKING_MODE:-}
export AGENT_E2E_TEST_BOOT_MODE=${AGENT_E2E_TEST_BOOT_MODE:-"ISO"}
export AGENT_CLEANUP_ISO_BUILDER_CACHE_LOCAL_DEV=${AGENT_CLEANUP_ISO_BUILDER_CACHE_LOCAL_DEV:-"false"}
export AGENT_RENDEZVOUS_NODE_HOSTNAME=${AGENT_RENDEZVOUS_NODE_HOSTNAME:-${CLUSTER_NAME}_master_0}

# HTTP boot server port used by the agent installer for PXE and minimal ISO
# Needed to be defined here since it's required also by the shared step 02_configure_host.sh
# to open a firewall port
export AGENT_BOOT_SERVER_PORT=${AGENT_BOOT_SERVER_PORT:-8089}

# Enable MCE deployment
export AGENT_DEPLOY_MCE=${AGENT_DEPLOY_MCE:-}

# Test of agent operators
export AGENT_OPERATORS=${AGENT_OPERATORS:-""}

SCENARIO=""
if [[ ! -z ${AGENT_E2E_TEST_SCENARIO} ]]; then
  IFS='_'
  read -r -a arr <<<"$AGENT_E2E_TEST_SCENARIO"
  delimiterCount=$(echo "$AGENT_E2E_TEST_SCENARIO" | tr -cd '_' | wc -c)
  unset IFS

  SCENARIO=${arr[0]}
  IP_STACK=$(echo "${arr[1]##*IP}" | tr V v)
  export IP_STACK

  if [[ "$delimiterCount" == "2" ]]; then
    export NETWORKING_MODE=${arr[2]}
    if [[ $NETWORKING_MODE != "DHCP" ]]; then
      invalidAgentValue
    fi
  fi

  case "$SCENARIO" in
      "5CONTROL" )
          export NUM_MASTERS=5
          export MASTER_VCPU=${MASTER_VCPU:-4}
          export MASTER_DISK=${MASTER_DISK:-100}
          export MASTER_MEMORY=${MASTER_MEMORY:-24576}
          export NUM_WORKERS=0
          ;;
      "4CONTROL" )
          export NUM_MASTERS=4
          export MASTER_VCPU=${MASTER_VCPU:-4}
          export MASTER_DISK=${MASTER_DISK:-100}
          export MASTER_MEMORY=${MASTER_MEMORY:-24576}
          export NUM_WORKERS=0
          ;;
      "CP2DUAL1" )
          export NUM_MASTERS=3
          export MASTER_VCPU=${MASTER_VCPU:-4}
          export MASTER_DISK=${MASTER_DISK:-100}
          export MASTER_MEMORY=${MASTER_MEMORY:-32768}
          export NUM_WORKERS=0
          # How many of the masters stay schedulable (dual-role); the rest are
          # tainted node-role.kubernetes.io/master=:NoSchedule post-install
          export NUM_SCHEDULABLE_MASTERS=${NUM_SCHEDULABLE_MASTERS:-1}
          if (( NUM_SCHEDULABLE_MASTERS < 1 )) || (( NUM_SCHEDULABLE_MASTERS >= NUM_MASTERS )); then
            echo "Found invalid value \"${NUM_SCHEDULABLE_MASTERS}\" for NUM_SCHEDULABLE_MASTERS. It must be >= 1 and < NUM_MASTERS (${NUM_MASTERS})."
            exit 1
          fi
          ;;
      "COMPACT" )
          export NUM_MASTERS=3
          export MASTER_VCPU=${MASTER_VCPU:-4}
          export MASTER_DISK=${MASTER_DISK:-100}
          export MASTER_MEMORY=${MASTER_MEMORY:-32768}
          export NUM_WORKERS=0
          ;;
      "TNA" )
          export NUM_MASTERS=2
          export MASTER_VCPU=${MASTER_VCPU:-8}
          export MASTER_DISK=${MASTER_DISK:-100}
          export MASTER_MEMORY=${MASTER_MEMORY:-32768}
          export NUM_ARBITERS=1
          export ARBITER_VCPU=${ARBITER_VCPU:-2}
          export ARBITER_MEMORY=${ARBITER_MEMORY:-8192}
          export ARBITER_DISK=${ARBITER_DISK:-50}
          export WORKER_DISK=${WORKER_DISK:-100}
          export NUM_WORKERS=${NUM_WORKERS:-0}
          ;;
      "TNF" )
          export NUM_MASTERS=2
          export MASTER_VCPU=${MASTER_VCPU:-8}
          export MASTER_DISK=${MASTER_DISK:-100}
          export MASTER_MEMORY=${MASTER_MEMORY:-32768}
          export NUM_WORKERS=${NUM_WORKERS:-0}
          export WORKER_DISK=${WORKER_DISK:-100}
          export ENABLE_TWO_NODE_FENCING="true"
          ;;
      "HA" )
          export NUM_MASTERS=3
          export MASTER_VCPU=${MASTER_VCPU:-4}
          export MASTER_DISK=${MASTER_DISK:-100}
          export MASTER_MEMORY=${MASTER_MEMORY:-24576}
          export NUM_WORKERS=2
          export WORKER_VCPU=${WORKER_VCPU:-4}
          export WORKER_DISK=${WORKER_DISK:-100}
          export WORKER_MEMORY=${WORKER_MEMORY:-16384}
          ;;
      "SNO" )
          export NUM_MASTERS=1
          export MASTER_VCPU=${MASTER_VCPU:-8}
          export MASTER_DISK=${MASTER_DISK:-100}
          export MASTER_MEMORY=${MASTER_MEMORY:-32768}
          export NUM_WORKERS=0
          export NETWORK_TYPE="OVNKubernetes"
          export AGENT_PLATFORM_TYPE="${AGENT_PLATFORM_TYPE:-"none"}"
          if [[ "${AGENT_PLATFORM_TYPE}" != "external" ]]  && [[ "${AGENT_PLATFORM_TYPE}" != "none" ]]; then
            echo "Invalid value ${AGENT_PLATFORM_TYPE}, use 'none' or 'external'."
            exit 1
          fi
          ;;
      "SNOMIN" )
          if is_lower_version "$OPENSHIFT_VERSION" "4.22"; then
              echo "SNOMIN is not supported on OCP version lower than 4.22, current version ${OPENSHIFT_VERSION:-\"none provided\"}."
              return 1
          fi
          export NUM_MASTERS=1
          export MASTER_VCPU=${MASTER_VCPU:-4}
          export MASTER_DISK=${MASTER_DISK:-100}
          export MASTER_MEMORY=${MASTER_MEMORY:-32768}
          export NUM_WORKERS=0
          export NETWORK_TYPE="OVNKubernetes"
          export AGENT_PLATFORM_TYPE="${AGENT_PLATFORM_TYPE:-"none"}"
          if [[ "${AGENT_PLATFORM_TYPE}" != "external" ]]  && [[ "${AGENT_PLATFORM_TYPE}" != "none" ]]; then
            echo "Invalid value ${AGENT_PLATFORM_TYPE}, use 'none' or 'external'."
            exit 1
          fi
          ;;
      *)
        invalidAgentValue
  esac

  # Increase master vCPU for agent OVE ISO installs or when certain operators like 'mtv' are used,
  # as some operators require more CPUs.
  if [ "${AGENT_E2E_TEST_BOOT_MODE}" == "ISO_NO_REGISTRY" ]; then
    if ((MASTER_VCPU < 10)); then
      export MASTER_VCPU=10
    fi
    if [ "${SCENARIO}" == "SNO" ]; then
       if ((MASTER_VCPU < 16)); then
        export MASTER_VCPU=16
      fi
    fi
    if [ "${SCENARIO}" == "HA" ]; then
       if ((WORKER_VCPU < 5)); then
        export WORKER_VCPU=5
      fi
    fi
    # Increase disk storage requirements for NoRegistryClusterInstall aka agent OVE ISO
    # Large storage size is used to catch any regression related to https://issues.redhat.com/browse/OCPBUGS-76382.
    case "$SCENARIO" in
      "SNO"|"COMPACT"|"HA"|"5CONTROL"|"4CONTROL"|"CP2DUAL1" )
          if ((MASTER_DISK < 300)); then
            export MASTER_DISK=300
          fi

          # The LVM operator is used by default and requires an additional disk
          export VM_EXTRADISKS=true
        ;;
    esac
  fi

  if [[ "$AGENT_OPERATORS" =~ "mtv" ]]; then
    if ((MASTER_VCPU < 9)); then
      export MASTER_VCPU=9
    fi
  fi

  if [ ! -z "${AGENT_DEPLOY_MCE}" ]; then
    # Assisted service will require at least two local volumes
    export VM_EXTRADISKS=true
    export VM_EXTRADISKS_LIST="vda vdb"
    export VM_EXTRADISKS_SIZE="10G"

    if ((MASTER_VCPU < 8)); then
      export MASTER_VCPU=8
    fi
    if ((MASTER_MEMORY < 32768)); then
      export MASTER_MEMORY=32768
    fi
  fi

  if [[ $IP_STACK != 'v4' ]] && [[ $IP_STACK != 'v6' ]] && [[ $IP_STACK != 'v4v6' ]]; then
    echo "Invalid value $IP_STACK for IP stack, use 'V4', 'V6', or 'V4V6'."
    exit 1
  fi

  # We're interested in booting a plain iPXE, so setting back the libivirt
  # firmware to the default
  if [[ "${AGENT_E2E_TEST_BOOT_MODE}" == "PXE" ]] || [[ "${AGENT_E2E_TEST_BOOT_MODE}" == "ISCSI" ]]; then
    LIBVIRT_FIRMWARE=bios
  fi
fi

# Validate NAT64 configuration. This must run after the agent scenario parsing
# above, which derives IP_STACK from AGENT_E2E_TEST_SCENARIO; validating earlier
# would only ever see the default IP_STACK and silently pass for v4/dual-stack
# agent scenarios.
if [[ "${ENABLE_NAT64:-false}" == "true" ]]; then
  if [[ "${IP_STACK:-v6}" != "v6" ]]; then
    error "ENABLE_NAT64=true requires IP_STACK=v6 (got IP_STACK=${IP_STACK:-v6})"
    exit 1
  fi
  if [[ "${HOST_IP_STACK:-${IP_STACK:-v6}}" != "v4" ]]; then
    error "ENABLE_NAT64=true requires HOST_IP_STACK=v4 (got HOST_IP_STACK=${HOST_IP_STACK:-${IP_STACK:-v6}})"
    exit 1
  fi
  # The IPv6-only in-cluster Ironic reaches redfish (sushy) over the host's native
  # IPv6 address, and reaches ipmi (vbmc, IPv4-only) via NAT64 translation of its
  # IPv4 address (see nat64_fixup_bmc_addresses). Allow redfish, redfish-virtualmedia,
  # ipmi and mixed; idrac/others are not emulated here, so still reject them.
  case "${BMC_DRIVER}" in
    redfish|redfish-virtualmedia|ipmi|mixed) ;;
    *)
      error "ENABLE_NAT64=true supports BMC_DRIVER redfish, redfish-virtualmedia, ipmi or mixed, got BMC_DRIVER=${BMC_DRIVER}"
      exit 1
      ;;
  esac
  # ipmi BMCs are reached through NAT64 by embedding their RFC1918 IPv4 address in
  # NAT64_PREFIX. RFC 6052 forbids using the well-known prefix 64:ff9b::/96 for
  # non-global (RFC1918) IPv4, so mixed/ipmi need a ULA prefix. Default one here
  # (exported before network.sh applies its own 64:ff9b default), and reject an
  # explicit well-known prefix rather than failing opaquely at BMC registration.
  if [[ "${BMC_DRIVER}" == "mixed" || "${BMC_DRIVER}" == "ipmi" ]]; then
    export NAT64_PREFIX=${NAT64_PREFIX:-"fd00:64::/96"}
    if [[ "${NAT64_PREFIX}" == 64:ff9b::* ]]; then
      error "ENABLE_NAT64=true with BMC_DRIVER=${BMC_DRIVER} cannot use the well-known NAT64 prefix ${NAT64_PREFIX} to reach the RFC1918 BMC network; set a ULA prefix, e.g. NAT64_PREFIX=fd00:64::/96"
      exit 1
    fi
    # nat64_embed_v4 embeds the BMC's IPv4 in the last 32 bits, which is only the
    # correct RFC 6052 layout for a /96 whose text ends in "::". Reject anything
    # else here rather than silently producing an unreachable BMC address.
    if [[ ! "${NAT64_PREFIX}" =~ ::/96$ ]]; then
      error "ENABLE_NAT64=true with BMC_DRIVER=${BMC_DRIVER} requires a /96 NAT64_PREFIX ending in '::' (e.g. fd00:64::/96) to embed the ipmi BMC IPv4 address, got NAT64_PREFIX=${NAT64_PREFIX}"
      exit 1
    fi
  fi
  # NAT64 provides external registry access, so image mirroring is skipped and no
  # local registry is created. Default MIRROR_IMAGES to false here (before the
  # registry-override decision later in this file) so the installer is not pointed
  # at a registry that was never stood up.
  export MIRROR_IMAGES=${MIRROR_IMAGES:-false}
fi

if [[ ! -z ${AGENT_E2E_TEST_BOOT_MODE} ]]; then
  case "$AGENT_E2E_TEST_BOOT_MODE" in
    "ISO" | "PXE" | "DISKIMAGE" | "ISCSI"| "ISO_NO_REGISTRY")
      # Valid value
      ;;
    *)
      printf "Found invalid value \"%s\" for AGENT_E2E_TEST_BOOT_MODE. Supported values: ISO (default), PXE, DISKIMAGE, ISCSI, or ISO_NO_REGISTRY." "$AGENT_E2E_TEST_BOOT_MODE"
      exit 1
      ;;
  esac
fi

if [[ ! "$AGENT_RENDEZVOUS_NODE_HOSTNAME" =~ ^${CLUSTER_NAME}_master_[0-9]+$ ]]; then
  echo "Found invalid value \"$AGENT_RENDEZVOUS_NODE_HOSTNAME\" for AGENT_RENDEZVOUS_NODE_HOSTNAME. Supported values must follow the pattern '${CLUSTER_NAME}_master_<NUMBER>'."
  exit 1
fi

if [[ "${SCENARIO}" == "SNO" ]]; then
  rendezvous_hostname="${CLUSTER_NAME}_master_0"
  if [[ "${AGENT_RENDEZVOUS_NODE_HOSTNAME}" != "${rendezvous_hostname}" ]]; then
    echo "Found invalid value \"$AGENT_RENDEZVOUS_NODE_HOSTNAME\" for AGENT_RENDEZVOUS_NODE_HOSTNAME.  When AGENT_E2E_TEST_SCENARIO=SNO_IPV4, AGENT_RENDEZVOUS_NODE_HOSTNAME must be '${rendezvous_hostname}', but got '${AGENT_RENDEZVOUS_NODE_HOSTNAME}'."
    exit 1
  fi
fi

# IPv6 implies image mirroring, unless NAT64 or the agent no-registry mode
# provides external registry access. Resolve that default here so that every
# entry point makes the same mirroring decision. IP_STACK defaults to v6 in
# network.sh; use the same effective default here.
if [[ "${IP_STACK:-v6}" = "v6" ]] && [[ "${ENABLE_NAT64:-false}" != "true" ]] &&
[[ "${AGENT_E2E_TEST_BOOT_MODE:-}" != "ISO_NO_REGISTRY" ]]; then
  export MIRROR_IMAGES=${MIRROR_IMAGES:-true}
fi

if [[ "${MIRROR_IMAGES,,}" != "false" ]] && [[ "${MIRROR_IMAGES,,}" == "true" || -z "${IP_STACK:-}" || "$IP_STACK" = "v6" ]]; then

   if [[ "${MIRROR_COMMAND}" == "oc-mirror" ]]; then
      # Use the string that is generated by the output of oc-mirror
      export LOCAL_IMAGE_URL_SUFFIX="openshift/release-images"
   fi

   # We're going to be using a locally modified release image
   if [[ ! -z ${AGENT_E2E_TEST_SCENARIO} ]]; then
        # For the agent installer version check, a valid tag must be supplied (not 'latest').
       if [[ ${#OPENSHIFT_RELEASE_TAG} = 64 ]] && [[ ${OPENSHIFT_RELEASE_TAG} =~ [:alnum:] ]]; then
         # If the tag is a digest, let's keep the override as OPENSHIFT_RELEASE_IMAGE
         # Since mirror-by-digest-only = true on the bootstrap
           export OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE="${OPENSHIFT_RELEASE_IMAGE}"
       else
           export OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE="${LOCAL_REGISTRY_DNS_NAME}:${LOCAL_REGISTRY_PORT}/${LOCAL_IMAGE_URL_SUFFIX}:${OPENSHIFT_RELEASE_TAG}"
       fi
   else
       # prepare_images.sh requires tag to be 'latest'
       export OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE="${LOCAL_REGISTRY_DNS_NAME}:${LOCAL_REGISTRY_PORT}/${LOCAL_IMAGE_URL_SUFFIX}:latest"
   fi
fi

# Custom OVE payloads assembled with "oc adm release new" do not
# require release mirroring, but still need a local destination.
if [[ "${AGENT_E2E_TEST_BOOT_MODE:-}" == "ISO_NO_REGISTRY" &&
      "${CUSTOM_PAYLOAD_BUILD_METHOD}" == "oc-adm" ]] &&
    env | grep -q '_LOCAL_REPO='; then

    export MIRROR_IMAGES=false
    export ENABLE_LOCAL_REGISTRY=true
    export OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE="${LOCAL_REGISTRY_DNS_NAME}:${LOCAL_REGISTRY_PORT}/openshift/release-images:${OPENSHIFT_RELEASE_TAG}"
fi

export AGENT_TEST_CASES=${AGENT_TEST_CASES:-}

export MASTER_MEMORY=${MASTER_MEMORY:-16384}
export MASTER_DISK=${MASTER_DISK:-60}
export MASTER_VCPU=${MASTER_VCPU:-8}

export ARBITER_MEMORY=${ARBITER_MEMORY:-8192}
export ARBITER_DISK=${ARBITER_DISK:-50}
export ARBITER_VCPU=${ARBITER_VCPU:-4}

export WORKER_MEMORY=${WORKER_MEMORY:-8192}
export WORKER_DISK=${WORKER_DISK:-60}
export WORKER_VCPU=${WORKER_VCPU:-4}

export EXTRA_WORKER_MEMORY=${EXTRA_WORKER_MEMORY:-${WORKER_MEMORY}}
export EXTRA_WORKER_DISK=${EXTRA_WORKER_DISK:-${WORKER_DISK}}
export EXTRA_WORKER_VCPU=${EXTRA_WORKER_VCPU:-${WORKER_VCPU}}

export ARM_WORKER_MEMORY=${ARM_WORKER_MEMORY:-${WORKER_MEMORY}}
export ARM_WORKER_DISK=${ARM_WORKER_DISK:-${WORKER_DISK}}
export ARM_WORKER_VCPU=${ARM_WORKER_VCPU:-${WORKER_VCPU}}

export PERSISTENT_IMAGEREG=${PERSISTENT_IMAGEREG:-false}
if [ "${OPENSHIFT_CI}" == true ] ; then
  # Disruptive CI tests require a image-registry backed by persistent storage
  export PERSISTENT_IMAGEREG=true
fi

export ENABLE_CAPI_E2E=${ENABLE_CAPI_E2E:-}

# Optional LLDP top-of-rack switch emulation on the libvirt tap devices
# (see config_example.sh)
export ENABLE_LLDP_TOR=${ENABLE_LLDP_TOR:-}
export LLDP_TOR_SYSTEM_NAME=${LLDP_TOR_SYSTEM_NAME:-lldp-switch}

# Optional top-of-rack BGP speaker on the baremetal network
# (see config_example.sh)
export ENABLE_BGP_TOR=${ENABLE_BGP_TOR:-}
export BGP_TOR_ASN=${BGP_TOR_ASN:-64513}
export BGP_CLUSTER_ASN=${BGP_CLUSTER_ASN:-64512}
export BGP_TOR_IMAGE=${BGP_TOR_IMAGE:-quay.io/frrouting/frr:9.1.0}
