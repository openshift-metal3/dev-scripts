#!/usr/bin/env bash
# Functions for the 'verify_static_ips' agent test case (see config_example.sh).
#
# After the installation completes, wait for the cluster to be stable and check
# that each node came up on its static IP: the node's InternalIP is the expected
# address and the node answers ssh there with the expected hostname. In ISCSI
# boot mode, also check that the node's iSCSI session is logged in and that its
# iSCSI NIC kept its address. This catches nodes that end up on DHCP instead of
# their static IPs (e.g. OCPBUGS-143026).
#
# Sourced by 06_agent_create_cluster.sh, after common.sh, network.sh and
# agent/common.sh. It doesn't depend on 06, so it can also be sourced to run the
# checks by hand against a live cluster.

# expected_static_ip <node_type> <node_num> - echo the static IP a node should
# have. This is the one place that knows where static IPs come from.
function expected_static_ip() {
    local node_type=$1
    local node_num=$2
    if [[ "${AGENT_E2E_TEST_BOOT_MODE}" == "ISO_NO_REGISTRY" ]]; then
        if has_agent_test_case agent_tui_static_ip; then
            staticIPForNode "${node_type}" "${node_num}"
            return
        fi
        # Static IPs set through the UI would be handled here.
        echo "ERROR: verify_static_ips: no static IP method enabled for ISO_NO_REGISTRY" >&2
        return 1
    fi
    local index
    index=$(agent_node_ip_index "${node_type}" "${node_num}") || return 1
    nth_ip "${EXTERNAL_SUBNET_V4}" "${index}"
}

# verify_static_ips_precheck - exit before the image is built if this setup has
# no static IPs to verify, or isn't supported by the test case.
function verify_static_ips_precheck() {
    local err=""
    if [[ "${AGENT_E2E_TEST_BOOT_MODE}" == "ISO_NO_REGISTRY" ]]; then
        # agent/common.sh forces NETWORKING_MODE=DHCP in this mode, so the
        # static method is decided by the test cases instead.
        if ! has_agent_test_case agent_tui_static_ip; then
            err="ISO_NO_REGISTRY without agent_tui_static_ip is a DHCP install, there are no static IPs to verify"
        fi
    elif [[ "${NETWORKING_MODE}" == "DHCP" ]]; then
        err="NETWORKING_MODE=DHCP, there are no static IPs to verify"
    fi
    if [[ "${IP_STACK}" != "v4" ]]; then
        err="only IP_STACK=v4 is supported (got '${IP_STACK}')"
    elif [[ "${AGENT_STATIC_IP_NODE0_ONLY}" == "true" ]]; then
        err="AGENT_STATIC_IP_NODE0_ONLY=true is not supported"
    elif [[ "${NODES_PLATFORM}" == "baremetal" ]]; then
        err="NODES_PLATFORM=baremetal is not supported"
    elif [[ "${AGENT_WAIT_FOR_INSTALL_COMPLETE:-}" == "false" ]]; then
        err="AGENT_WAIT_FOR_INSTALL_COMPLETE=false skips the checks"
    fi
    if [[ -n "${err}" ]]; then
        echo "ERROR: verify_static_ips: ${err}"
        exit 1
    fi
}

# verify_cluster_stable - wait for the cluster version to be available and the
# cluster operators to settle.
function verify_cluster_stable() {
    local i attempts=120
    for (( i=1; i<=attempts; i++ )); do
        if oc wait clusterversion version --for=condition=Available=True --timeout=1s &&
           oc wait clusterversion version --for=condition=Progressing=False --timeout=1s; then
            break
        fi
        oc get clusterversion --no-headers || true
        sleep 30
    done
    if (( i > attempts )); then
        echo "ERROR: verify_static_ips: cluster not available after 60 minutes"
        return 1
    fi
    if ! oc adm wait-for-stable-cluster --minimum-stable-period=1m --timeout=60m; then
        echo "ERROR: verify_static_ips: cluster operators not stable after 60 minutes"
        return 1
    fi
}

function verify_hostname_format() {
    case "$1" in
        master)  echo "${MASTER_HOSTNAME_FORMAT}" ;;
        arbiter) echo "${ARBITER_HOSTNAME_FORMAT}" ;;
        worker)  echo "${WORKER_HOSTNAME_FORMAT}" ;;
    esac
}

# verify_node_static_ip <node_type> <node_num> - check that the node's InternalIP
# is its static IP, and that it answers ssh there with its hostname.
function verify_node_static_ip() {
    local node_type=$1
    local node_num=$2
    local name ip actual i
    # shellcheck disable=SC2059
    name="$(printf "$(verify_hostname_format "${node_type}")" "${node_num}")"
    ip="$(expected_static_ip "${node_type}" "${node_num}")" || return 1

    actual=$(oc get node "${name}" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>&1) || true
    if [[ "${actual}" != "${ip}" ]]; then
        echo "ERROR: verify_static_ips: ${name} expected ${ip}, got '${actual}'"
        return 1
    fi

    actual=""
    for (( i=1; i<=10; i++ )); do
        actual=$(timeout 30 ${SSH} "core@${ip}" hostname 2>/dev/null) && [[ -n "${actual}" ]] && break
        actual=""
        echo "Waiting for ${name} to answer ssh at ${ip} (attempt ${i}/10)"
        sleep 30
    done
    if [[ "${actual}" != "${name}" && "${actual%%.*}" != "${name}" ]]; then
        echo "ERROR: verify_static_ips: ${name} at ${ip}: expected hostname ${name}, got '${actual}'"
        return 1
    fi
    echo "Verified ${name} is on its static IP ${ip}"
}

# verify_node_iscsi <node_type> <node_num> - check that the node's iSCSI session
# is logged in and that its iSCSI NIC has its address.
function verify_node_iscsi() {
    local node_type=$1
    local node_num=$2
    local name ip iqn mac nic_ip sessions nic addr
    # shellcheck disable=SC2059
    name="$(printf "$(verify_hostname_format "${node_type}")" "${node_num}")"
    ip="$(expected_static_ip "${node_type}" "${node_num}")" || return 1
    iqn="${ISCSI_INITIATOR_BASE}:${node_type}-${node_num}"
    mac="$(iscsi_nic_mac "${node_type}" "${node_num}")" || return 1
    nic_ip="$(iscsi_nic_ip "${node_type}" "${node_num}")" || return 1

    sessions=$(timeout 30 ${SSH} "core@${ip}" sudo iscsiadm -m session 2>&1) || true
    if [[ "${sessions}" != *"${iqn}"* ]]; then
        echo "ERROR: verify_static_ips: ${name} has no iSCSI session to ${iqn}, got '${sessions}'"
        return 1
    fi

    nic=$(timeout 30 ${SSH} "core@${ip}" ip -o link | awk -v mac="${mac}" 'index(tolower($0), mac) {sub(/:$/, "", $2); print $2; exit}') || true
    addr=""
    if [[ -n "${nic}" ]]; then
        addr=$(timeout 30 ${SSH} "core@${ip}" ip -o -4 addr show dev "${nic}") || true
    fi
    if [[ "${addr}" != *"inet ${nic_ip}/"* ]]; then
        echo "ERROR: verify_static_ips: ${name} iSCSI NIC '${nic}' (${mac}) expected ${nic_ip}, got '${addr}'"
        return 1
    fi
    echo "Verified ${name} iSCSI session ${iqn} and NIC ${nic} at ${nic_ip}"
}

# run_verify_static_ips - run all the checks, reporting every failing node
# before returning 1. The node checks run even if the cluster doesn't settle,
# since a node off its static IP is a likely cause.
function run_verify_static_ips() {
    local node_type count n rc=0
    echo "Running test case: verify_static_ips"
    oc get nodes -o wide || true
    verify_cluster_stable || rc=1
    for node_type in master arbiter worker; do
        case "${node_type}" in
            master)  count=${NUM_MASTERS} ;;
            arbiter) count=${NUM_ARBITERS:-0} ;;
            worker)  count=${NUM_WORKERS} ;;
        esac
        for (( n=0; n<count; n++ )); do
            if ! verify_node_static_ip "${node_type}" "${n}"; then
                rc=1
                continue
            fi
            if [[ "${AGENT_E2E_TEST_BOOT_MODE}" == "ISCSI" ]] && ! verify_node_iscsi "${node_type}" "${n}"; then
                rc=1
            fi
        done
    done
    oc get nodes -o wide || true
    if (( rc != 0 )); then
        echo "ERROR: verify_static_ips test case failed"
        return 1
    fi
    echo "Finished test case: verify_static_ips"
}
