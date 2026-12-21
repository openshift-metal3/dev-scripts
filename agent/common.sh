#!/usr/bin/env bash
set -euxo pipefail

# Internal marker: this deploy is agent-based. Set here because agent/common.sh is
# sourced only by the agent entrypoints, never by the classic IPI flow. Used to
# gate agent-vs-classic behaviour in the shared validation.sh.
export AGENT_INSTALL=true

export AGENT_STATIC_IP_NODE0_ONLY=${AGENT_STATIC_IP_NODE0_ONLY:-"false"}
export AGENT_NMSTATE_DHCP=${AGENT_NMSTATE_DHCP:-"false"}

export AGENT_USE_ZTP_MANIFESTS=${AGENT_USE_ZTP_MANIFESTS:-"false"}

export AGENT_USE_APPLIANCE_MODEL=${AGENT_USE_APPLIANCE_MODEL:-"false"}
export AGENT_APPLIANCE_HOTPLUG=${AGENT_APPLIANCE_HOTPLUG:-"false"}
export AGENT_PLATFORM_TYPE=${AGENT_PLATFORM_TYPE:-"baremetal"}
export AGENT_PLATFORM_NAME=${AGENT_PLATFORM_NAME:-"oci"}
export AGENT_ROOT_DEVICE_HINTS=${AGENT_ROOT_DEVICE_HINTS:-""}

export AGENT_BM_HOSTS_IN_INSTALL_CONFIG=${AGENT_BM_HOSTS_IN_INSTALL_CONFIG:-"false"}

export AGENT_MINIMAL_ISO=${AGENT_MINIMAL_ISO:-"false"}
# OVE ISO build method: "script" uses build-ove-image.sh, "container" uses Dockerfile-based build
export AGENT_ISO_NO_REGISTRY_BUILD_METHOD=${AGENT_ISO_NO_REGISTRY_BUILD_METHOD:-"script"}

# Optional: use a pre-built OVE ISO instead of building one locally (ISO_NO_REGISTRY mode).
# When set, the ISO build (create_agent_iso_no_registry) is skipped and the ISO is obtained
# from this source. Accepts one of:
#   - a quay.io/redhat-user-workloads/... container image ref (ISO extracted from the image)
#   - a local path/filename to an already-downloaded ISO
# Direct https downloads (mirror.openshift.com / Red Hat content-gateway) are not supported
# because they require Red Hat SSO authentication; download those ISOs separately and pass
# the resulting local file path here.
export AGENT_OVE_ISO_SOURCE=${AGENT_OVE_ISO_SOURCE:-""}

export BOND_CONFIG=${BOND_CONFIG:-"none"}

export ISCSI_NETWORK="iscsi"
export ISCSI_INITIATOR_BASE="iqn.2024-01.ostest.test.metalkube.org"
export ISCSI_NETWORK_SUBNET=${ISCSI_NETWORK_SUBNET:-"192.168.145"}
export ISCSI_DEVICE_NAME=${ISCSI_DEVICE_NAME:-"/dev/sdb"}

# Deterministic MAC for a node's iSCSI NIC. The NIC is only attached to the domain in
# 06_agent_create_cluster.sh, after agent-config.yaml has been rendered, so libvirt's
# generated MAC is not known in time to describe the NIC in the static networkConfig.
# Both places derive it from here instead.
function iscsi_nic_mac() {
    local node_type=${1}
    local node_num=${2}
    local base
    case "${node_type}" in
        master)  base=0 ;;
        arbiter) base=64 ;;
        worker)  base=128 ;;
        extraworker) base=192 ;;
        *)
            echo "ERROR: iscsi_nic_mac: unknown node type '${node_type}'" >&2
            return 1
            ;;
    esac
    printf '52:54:00:91:45:%02x' $((base + node_num))
}

# Reserved address of a node's iSCSI NIC, on the iscsi network. Used both for the DHCP
# reservation that iPXE (and so iBFT) gets, and for the networkConfig of the installed
# system, so the NIC keeps the address it booted with.
function iscsi_nic_ip() {
    local node_type=${1}
    local node_num=${2}
    local offset
    case "${node_type}" in
        master)  offset=0 ;;
        arbiter) offset=${NUM_MASTERS} ;;
        worker)  offset=$((NUM_MASTERS + ${NUM_ARBITERS:-0})) ;;
        extraworker) offset=$((NUM_MASTERS + ${NUM_ARBITERS:-0} + NUM_WORKERS)) ;;
        *)
            echo "ERROR: iscsi_nic_ip: unknown node type '${node_type}'" >&2
            return 1
            ;;
    esac
    echo "${ISCSI_NETWORK_SUBNET}.$((20 + offset + node_num))"
}

# Host index, within EXTERNAL_SUBNET_V4/V6, of a node's baremetal address as set
# in agent-config.yaml. Ordered masters, arbiters, workers, extra workers.
function agent_node_ip_index() {
    local node_type=${1}
    local node_num=${2}
    local base=80   # outside the range used for DHCP
    local offset
    if [[ "${NETWORKING_MODE}" == "DHCP" ]]; then
        base=20
    fi
    case "${node_type}" in
        master)  offset=0 ;;
        arbiter) offset=${NUM_MASTERS} ;;
        worker)  offset=$((NUM_MASTERS + ${NUM_ARBITERS:-0})) ;;
        extraworker) offset=$((NUM_MASTERS + ${NUM_ARBITERS:-0} + NUM_WORKERS)) ;;
        *)
            echo "ERROR: agent_node_ip_index: unknown node type '${node_type}'" >&2
            return 1
            ;;
    esac
    echo $((base + offset + node_num))
}

# For OVE CI jobs, this config var may be provided directly as a dependency by the test.
# If set, it will be used by the build_ove_iso_script. Such feature will be mainly used
# to test the Appliance repo in the Prow CI.
if [ "${AGENT_E2E_TEST_BOOT_MODE}" == "ISO_NO_REGISTRY" ]; then
    export APPLIANCE_IMAGE=${APPLIANCE_IMAGE:-""}
else
    # Image reference for OpenShift-based Appliance Builder.
    # See: https://github.com/openshift/appliance
    export APPLIANCE_IMAGE=${APPLIANCE_IMAGE:-"quay.io/edge-infrastructure/openshift-appliance:latest"}
fi

# Override command name in case of extraction
export OPENSHIFT_INSTALLER_CMD="openshift-install"

# Location of extra manifests
export EXTRA_MANIFESTS_PATH="${OCP_DIR}/openshift"

# Set required config vars for the http boot server
# The necessary files will be copied to boot-artifacts by the installer for either:
# 1. PXE, when the 'openshift-install agent create pxe-files' command is run
# 2. Minimal ISO, when the 'openshift-install agent create image' command is run and bootArtifacts is set
#    in install-config.yaml, OR
# 3. ISCSI, to contain the iPXE file needed for iSCSI booting
export BOOT_SERVER_DIR=${WORKING_DIR}/boot-artifacts
export PXE_BOOT_FILE=agent.$(uname -m).ipxe
# FIXME:  agent/common.sh is sourced without network.sh
# wrap_if_ipv6 and PROVISIONING_HOST_EXTERNAL_IP are undefined
# errors masked by export which returns true
# shellcheck disable=SC2155,SC2086
export BOOT_SERVER_URL=http://$(wrap_if_ipv6 ${PROVISIONING_HOST_EXTERNAL_IP:-}):${AGENT_BOOT_SERVER_PORT}

# Configure the instances for PXE booting
function agent_pxe_boot() {
    for (( n=0; n<${2}; n++ ))
      do
          name=${CLUSTER_NAME}_${1}_${n}
          sudo virt-xml "${name}" --edit target=sda --disk="boot_order=1"
          sudo virt-xml "${name}" --edit source="${BAREMETAL_NETWORK_NAME}" --network="boot_order=2" --start
      done
}

function getReleaseImage() {
    local releaseImage=${OPENSHIFT_RELEASE_IMAGE}
    if [[ ! -z "${MIRROR_IMAGES}" && "${MIRROR_IMAGES,,}" != "false" ]]; then
        releaseImage="${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}"
    # If not installing from src, let's use the current version from the binary
    elif [ -z "$KNI_INSTALL_FROM_GIT" ]; then
      local openshift_install
      openshift_install="$(realpath "${OCP_DIR}/openshift-install")"
      releaseImage=$("${openshift_install}" --dir="${OCP_DIR}" version | grep "release image" | cut -d " " -f 3)
    fi
    echo "${releaseImage}"
}

# External load balancer configuration.
# The following ports are opened in firewalld so that libvirt VMs can communicate with haproxy.
export MACHINE_CONFIG_SERVER_PORT=22623
export KUBE_API_PORT=6443
export INGRESS_ROUTER_PORT=443
export AGENT_NODE0_IPSV6=${AGENT_NODE0_IPSV6:-}

# Modifies the baremetal network to be fully isolated.
export AGENT_ISOLATED_NETWORK=${AGENT_ISOLATED_NETWORK:-"false"}

if [ "${AGENT_E2E_TEST_BOOT_MODE}" == "ISO_NO_REGISTRY" ] ; then
    # Set isolated network to true for truly disconnected OVE env
    # in case of agent ISO with no registry
    export AGENT_ISOLATED_NETWORK=true
    # ISO_NO_REGISTRY mode doesn't pre-configure IPs, so nodes use DHCP
    # Make sure the hosts file reflects the DHCP IP range
    if [[ -z "${NETWORKING_MODE}" ]]; then
        export NETWORKING_MODE="DHCP"
    fi
fi

# Valid AGENT_TEST_CASES entries (see config_example.sh).
export AGENT_VALID_TEST_CASES="bad_dns agent_tui_static_ip verify_static_ips"

# has_agent_test_case <name> - succeed if <name> is exactly one of the
# comma-separated AGENT_TEST_CASES entries (leading and trailing whitespace is
# ignored and newlines count as commas, as in agent-config_yaml.j2). The match
# is case-sensitive even under the caller's nocasematch.
function has_agent_test_case() {
    local entry entries restore rc=1 cases=${AGENT_TEST_CASES:-}
    restore=$(shopt -p nocasematch || true)
    shopt -u nocasematch
    IFS=, read -ra entries <<< "${cases//$'\n'/,}"
    for entry in "${entries[@]}"; do
        read -r entry <<< "${entry}"
        if [[ "${entry}" == "$1" ]]; then
            rc=0
            break
        fi
    done
    ${restore}
    return ${rc}
}

# validate_agent_test_cases - exit if AGENT_TEST_CASES has an unknown entry (a
# typo or a renamed test case), which would otherwise be silently ignored.
function validate_agent_test_cases() {
    local entry entries cases=${AGENT_TEST_CASES:-}
    IFS=, read -ra entries <<< "${cases//$'\n'/,}"
    for entry in "${entries[@]}"; do
        read -r entry <<< "${entry}"
        [[ -z "${entry}" ]] && continue
        if ! AGENT_TEST_CASES="${AGENT_VALID_TEST_CASES// /,}" has_agent_test_case "${entry}"; then
            echo "ERROR: unknown AGENT_TEST_CASES entry '${entry}'; valid: ${AGENT_VALID_TEST_CASES// /, }"
            exit 1
        fi
    done
}

# Static IP assignment for the 'agent_tui_static_ip' agent TUI test case.
# The rendezvous node (first master) is assigned .80 and each subsequent node
# increments by one, ordered masters, then workers, then arbiters.
export AGENT_STATIC_IP_PREFIX="192.168.111"
export AGENT_STATIC_IP_BASE=80

# staticIPForNode <node_type> <index> - echo the static IP assigned to a node.
function staticIPForNode() {
    local node_type=$1
    local index=$2
    local offset=0
    case "${node_type}" in
        master) offset=0 ;;
        worker) offset=${NUM_MASTERS} ;;
        arbiter) offset=$(( NUM_MASTERS + NUM_WORKERS )) ;;
    esac
    echo "${AGENT_STATIC_IP_PREFIX}.$(( AGENT_STATIC_IP_BASE + offset + index ))"
}

function getRendezvousIP() {
    # For the 'agent_tui_static_ip' test case the rendezvous node is assigned a
    # known static IP via the agent TUI, so return that directly.
    if has_agent_test_case agent_tui_static_ip; then
        staticIPForNode master 0
        return
    fi
    if [[ "${NODES_PLATFORM}" == "baremetal" ]]; then
        echo "${AGENT_BAREMETAL_IPS%%,*}"
        return
    fi
    node_zero_mac_address=$(sudo virsh domiflist "${AGENT_RENDEZVOUS_NODE_HOSTNAME}" | awk '$3 == "ostestbm" {print $5}')
    # ip neigh can return multiple addresses (IPv4, link-local IPv6, global IPv6)
    # on separate lines. Filter to a single appropriate address.
    rendezvousIP=$(ip neigh | grep "$node_zero_mac_address" | awk '{print $1}')
    if [[ "${AGENT_E2E_TEST_BOOT_MODE}" == "ISO_NO_REGISTRY" ]]; then
        if [[ "${IP_STACK}" == "v6" ]]; then
            # IPv6-only: filter out link-local addresses and get global/ULA IPv6
	    rendezvousIP=$(echo "$rendezvousIP" | tr ' ' '\n' | grep -vE '^fe[89ab][0-9a-f]:' | head -n1)
        elif [[ "${IP_STACK}" == "v4v6" || "${IP_STACK}" == "v6v4" ]]; then
            # Dualstack: prefer the IPv4 address
            rendezvousIP=$(echo "$rendezvousIP" | grep -E '^[0-9]+\.' | head -n1)
        fi
    fi
    echo "$rendezvousIP" | head -n1 | awk '{print $1}'
}

function getAgentISOBuilderImage() {
    full_ocp_version=$(skopeo inspect --no-tags --authfile "$PULL_SECRET_FILE" "docker://$OPENSHIFT_RELEASE_IMAGE" | jq -r '.Labels["io.openshift.release"]')
    major_minor_patch_version=$(echo "\"$full_ocp_version\"" | jq -r 'split("-")[0]')
    major_minor_version=$(echo "$major_minor_patch_version" | cut -d'.' -f1,2 )
    agent_iso_builder_image="quay-proxy.ci.openshift.org/openshift/ci:ocp_${major_minor_version}_agent-iso-builder"
    echo "${agent_iso_builder_image}"
}

function get_repo_overrides() {
    env | grep '_LOCAL_REPO=' | grep -o '^[^=]*' || true
}

# CP2DUAL1 scenario setup: make NUM_MASTERS - NUM_SCHEDULABLE_MASTERS masters
# pure control-plane nodes by tainting them node-role.kubernetes.io/master=:NoSchedule,
# leaving only the first NUM_SCHEDULABLE_MASTERS masters schedulable (dual-role).
# The installer reports infrastructureTopology=HighlyAvailable for a cluster with
# no compute nodes, which makes infra operators (ingress, monitoring, ...) run HA
# replicas that cannot all fit on a single schedulable node. Switch the topology
# to SingleReplica and pin the default router to one replica before tainting.
# The taints are applied while spec.mastersSchedulable stays true (the compact
# default); setting it to false would taint *all* masters. Note that the
# machine-config-operator node controller may strip the taints again if the
# Scheduler config is reconciled later; 08_agent_post_install_validation.sh
# verifies they persist.
function cp2dual1_setup() {
    if [[ "${SCENARIO:-}" != "CP2DUAL1" ]] || [[ -z ${NUM_SCHEDULABLE_MASTERS:-} ]]; then
        return 0
    fi

    oc patch infrastructure cluster --subresource=status --type=merge \
        -p '{"status":{"infrastructureTopology":"SingleReplica"}}'
    oc patch ingresscontroller/default -n openshift-ingress-operator --type=merge \
        -p '{"spec":{"replicas":1}}'

    local nodes_out master_nodes tainted_nodes node
    if ! nodes_out=$(oc get nodes --selector=node-role.kubernetes.io/master -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'); then
        echo "ERROR: failed to list control plane nodes."
        return 1
    fi

    mapfile -t master_nodes < <(printf '%s\n' "$nodes_out" | sort)

    if (( ${#master_nodes[@]} < NUM_MASTERS )); then
        echo "ERROR: expected at least ${NUM_MASTERS} control plane nodes to select from, got ${#master_nodes[@]}."
        return 1
    fi

    tainted_nodes=( "${master_nodes[@]:$NUM_SCHEDULABLE_MASTERS}" )

    local taint_count=$(( NUM_MASTERS - NUM_SCHEDULABLE_MASTERS ))

    for node in "${tainted_nodes[@]}"; do
        if ! oc adm taint nodes "$node" node-role.kubernetes.io/master=:NoSchedule; then
            # Tolerate only an already-correct taint; propagate other failures
            if ! oc get node "$node" -o json | \
                jq -e '.spec.taints[]? | select(.key == "node-role.kubernetes.io/master" and .effect == "NoSchedule")' >/dev/null; then
                echo "ERROR: failed to taint control plane node ${node}."
                return 1
            fi
        fi
        # Compact masters also carry the worker role label; remove it so the
        # tainted nodes are pure control plane and only the first
        # NUM_SCHEDULABLE_MASTERS masters keep the worker role.
        if ! oc label node "$node" node-role.kubernetes.io/worker-; then
            # Tolerate only an already-absent label; propagate other failures
            if [[ -n "$(oc get node "$node" -o jsonpath='{.metadata.labels.node-role\.kubernetes\.io/worker}')" ]]; then
                echo "ERROR: failed to remove the worker role label from ${node}."
                return 1
            fi
        fi
    done

    # Verify the final state before reporting success
    local actual_tainted
    actual_tainted=$(oc get nodes --selector=node-role.kubernetes.io/master -o json | \
        jq -r '[.items[] | select(.spec.taints[]? | .key == "node-role.kubernetes.io/master" and .effect == "NoSchedule")] | length')
    if (( actual_tainted != taint_count )); then
        echo "ERROR: expected ${taint_count} tainted control plane nodes after setup, got ${actual_tainted}."
        return 1
    fi

    # Let the infra operators reschedule their workloads onto the schedulable
    # master(s) and settle with the new topology
    oc adm wait-for-stable-cluster --minimum-stable-period=2m --timeout=30m
}
