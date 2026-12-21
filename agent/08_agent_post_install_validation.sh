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

# CP2DUAL1 scenario validation: every master except the first
# NUM_SCHEDULABLE_MASTERS must carry the node-role.kubernetes.io/master=:NoSchedule
# taint. The taints are applied by cp2dual1_setup in 06_agent_create_cluster.sh;
# this only verifies that they are in place and that they persisted after the
# cluster settled, and that infra workloads run with a single-replica topology.
# Skipped when 06 exits before install-complete, since the setup never ran.
if [[ "${SCENARIO:-}" == "CP2DUAL1" ]] && [[ -n ${NUM_SCHEDULABLE_MASTERS:-} ]] && \
   [[ "${AGENT_WAIT_FOR_INSTALL_COMPLETE}" != "false" ]]; then
  taint_count=$(( NUM_MASTERS - NUM_SCHEDULABLE_MASTERS ))

  taint_check() {
    local actual_tainted
    actual_tainted=$(oc get nodes --selector=node-role.kubernetes.io/master -o json | \
      jq -r '[.items[] | select(.spec.taints[]? | .key == "node-role.kubernetes.io/master" and .effect == "NoSchedule")] | length')
    (( actual_tainted == taint_count ))
  }

  # Only the first NUM_SCHEDULABLE_MASTERS masters may keep the worker role
  # label; cp2dual1_setup removes it from the tainted ones.
  worker_label_check() {
    local actual_workers
    actual_workers=$(oc get nodes --selector=node-role.kubernetes.io/worker -o json | \
      jq -r '.items | length')
    (( actual_workers == NUM_SCHEDULABLE_MASTERS ))
  }

  settle_attempts=0
  stable_checks=0
  # Require the taint state to hold consistently over a 60s settle window
  # (6 consecutive passing checks 10s apart) so a machine-config-operator
  # reconciliation that removes the taints after an initial pass cannot
  # slip through unnoticed.
  while (( stable_checks < 6 )); do
    if taint_check && worker_label_check; then
      stable_checks=$(( stable_checks + 1 ))
    else
      stable_checks=0
    fi
    # Accept success as soon as it is reached, before applying the attempt
    # limit, so six consecutive passing checks ending at the last permitted
    # attempt are not reported as failure.
    if (( stable_checks >= 6 )); then
      break
    fi
    settle_attempts=$(( settle_attempts + 1 ))
    if (( settle_attempts >= 36 )); then
      echo "Post install validation failed. Expected $taint_count tainted control plane nodes (and $NUM_SCHEDULABLE_MASTERS worker-labeled nodes) that persisted after reconciliation settled."
      exit 1
    fi
    sleep 10
  done

  # Validation: reported cluster topologies
  control_plane_topology=$(oc get infrastructure cluster -o jsonpath='{.status.controlPlaneTopology}')
  infrastructure_topology=$(oc get infrastructure cluster -o jsonpath='{.status.infrastructureTopology}')
  echo "controlPlaneTopology: ${control_plane_topology}, infrastructureTopology: ${infrastructure_topology}"
  if [[ "${control_plane_topology}" != "HighlyAvailable" ]] || [[ "${infrastructure_topology}" != "SingleReplica" ]]; then
    echo "Post install validation failed. Expected controlPlaneTopology HighlyAvailable and infrastructureTopology SingleReplica."
    exit 1
  fi

  # Validation: ingress runs a single router replica on the schedulable master(s)
  oc wait co/ingress --for=condition=Available=True --timeout=10m
  oc wait co/ingress --for=condition=Degraded=False --timeout=10m
  ready_routers=$(oc get deployment/router-default -n openshift-ingress -o jsonpath='{.status.readyReplicas}')
  if [[ "${ready_routers}" != "1" ]]; then
    echo "Post install validation failed. Expected 1 ready router-default replica, found ${ready_routers:-0}."
    exit 1
  fi
fi

oc get clusterversion
