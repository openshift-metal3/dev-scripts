#!/usr/bin/env bash
set -euxo pipefail

SCRIPTDIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )/.." && pwd )"

LOGDIR="${SCRIPTDIR}/logs"
source "$SCRIPTDIR/logging.sh"
source "$SCRIPTDIR/common.sh"

if [[ "${AGENT_E2E_TEST_BOOT_MODE}" == "ISO_NO_REGISTRY" ]]; then
    MAX_ATTEMPTS=120
    SLEEP_SECONDS=30  # Wait time between connection attempts
    ATTEMPT_COUNT=0

    echo "Starting oc wait retry loop for API connection up to 60 minutes..."
    set +x  # Disable debug tracing for cleaner output
    while ! oc wait clusterversion version --for=condition=Available=True --timeout=1s 2>/dev/null; do
        ATTEMPT_COUNT=$((ATTEMPT_COUNT + 1))
        if [ $ATTEMPT_COUNT -ge $MAX_ATTEMPTS ]; then
            echo ""
            set -x  # Re-enable debug tracing
            echo "ERROR: API server connection failed after $MAX_ATTEMPTS attempts over 60 minutes."
            exit 1
        fi

        echo -n "."
        sleep $SLEEP_SECONDS
    done
    echo ""
    set -x  # Re-enable debug tracing
    echo "SUCCESS: API server connection established and ClusterVersion is available."
    # Run subsequent commands after successful cluster setup
    oc get packagemanifests -n openshift-marketplace
fi

installed_control_plane_nodes=$(oc get nodes --selector=node-role.kubernetes.io/master | grep -cv AGE)

oc get nodes

if (( NUM_MASTERS != installed_control_plane_nodes )); then
  echo "Post install validation failed. Expected $NUM_MASTERS control plane nodes but found $installed_control_plane_nodes."
  exit 1
fi

# CP2DUAL1 scenario: taint all masters except the first NUM_SCHEDULABLE_MASTERS
# so they become pure control-plane nodes (no user or infra workloads land on
# them). Cluster still reports controlPlaneTopology=HighlyAvailable and
# infrastructureTopology=SingleReplica as computed at install time (compact).
if [[ "${SCENARIO:-}" == "CP2DUAL1" ]] && [[ -n ${NUM_SCHEDULABLE_MASTERS:-} ]]; then
  # While spec.mastersSchedulable is true (the installer default for compact,
  # since there are no compute nodes), the cluster-kube-scheduler-operator
  # reconciliation (makeMasterNodeSchedulable) strips
  # node-role.kubernetes.io/master=:NoSchedule from every master node, so
  # taints applied here would not persist. Setting mastersSchedulable:false
  # instead would taint *all* masters, including the one that must stay
  # schedulable. Freeze the operator's reconciliation by setting its CR to
  # Unmanaged before applying the taints.
  # Restore with: oc patch scheduler cluster --type=merge -p '{"spec":{"managementState":"Managed"}}'
  oc patch scheduler cluster --type=merge -p '{"spec":{"managementState":"Unmanaged"}}'

  mapfile -t master_nodes < <(oc get nodes --selector=node-role.kubernetes.io/master -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort)

  tainted_nodes=( "${master_nodes[@]:$NUM_SCHEDULABLE_MASTERS}" )

  taint_count=$(( NUM_MASTERS - NUM_SCHEDULABLE_MASTERS ))

  for node in "${tainted_nodes[@]}"; do
    oc adm taint nodes "$node" node-role.kubernetes.io/master=:NoSchedule || true
  done

  # Validation: exactly taint_count masters carry the master NoSchedule taint.
  # Re-check over a settle period so that a late scheduler-operator
  # reconciliation that removed the taints cannot pass unnoticed.
  taint_check() {
    local actual_tainted
    actual_tainted=$(oc get nodes --selector=node-role.kubernetes.io/master -o json | \
      jq -r '.items[] | select(.spec.taints[]? | .key == "node-role.kubernetes.io/master" and .effect == "NoSchedule") | .metadata.name' | wc -l)
    (( actual_tainted == taint_count ))
  }

  settle_attempts=0
  until taint_check || (( settle_attempts >= 6 )); do
    (( settle_attempts += 1 ))
    sleep 10
  done

  if ! taint_check; then
    echo "Post install validation failed. The $taint_count master taints did not persist after reconciliation settled (expected $taint_count tainted control plane nodes)."
    exit 1
  fi

  # Validation: reported cluster topologies
  control_plane_topology=$(oc get infrastructure cluster -o jsonpath='{.status.controlPlaneTopology}')
  infrastructure_topology=$(oc get infrastructure cluster -o jsonpath='{.status.infrastructureTopology}')
  echo "controlPlaneTopology: ${control_plane_topology}, infrastructureTopology: ${infrastructure_topology}"
fi

oc get clusterversion
