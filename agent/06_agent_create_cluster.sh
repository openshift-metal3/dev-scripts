#!/usr/bin/env bash
set -euxo pipefail
shopt -s nocasematch

SCRIPTDIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )/.." && pwd )"
ARCH=$(uname -m)

CDROM_BUS="sata"
if [[ "${ARCH}" == "aarch64" ]]; then
    CDROM_BUS="scsi"
fi

LOGDIR="${SCRIPTDIR}/logs"
source "$SCRIPTDIR/logging.sh"
source "$SCRIPTDIR/common.sh"
source "$SCRIPTDIR/network.sh"
source "$SCRIPTDIR/utils.sh"
source "$SCRIPTDIR/validation.sh"
source "$SCRIPTDIR/release_info.sh"
source "$SCRIPTDIR/agent/common.sh"
source "$SCRIPTDIR/agent/iscsi_utils.sh"
source "$SCRIPTDIR/agent/verify_static_ips.sh"
source "$SCRIPTDIR/agent/iso_no_registry.sh"

early_deploy_validation
validate_agent_test_cases
if has_agent_test_case verify_static_ips; then
    verify_static_ips_precheck
fi

function create_pxe_files() {
    local asset_dir=${1}
    local openshift_install=${2}
    "${openshift_install}" --dir="${asset_dir}" --log-level=debug agent create pxe-files
}

function create_image() {
    local asset_dir=${1}
    local openshift_install=${2}

    if [ "${AGENT_USE_APPLIANCE_MODEL}" == true ]; then
      create_factory_image
    else
      create_automated_image
    fi
}

function create_automated_image() {
    "${openshift_install}" --dir="${asset_dir}" --log-level=debug agent create image
}

function create_factory_image() {
    config_image_drive="sdd"

    # The command to create the config-image must be run out of a separate asset directory using same assets
    mkdir -p "${config_image_dir}"
    if [[ ${AGENT_USE_ZTP_MANIFESTS} == true ]]; then
       mkdir -p "${config_image_dir}/cluster-manifests"
       cp "${asset_dir}"/cluster-manifests/*.yaml "${config_image_dir}/cluster-manifests/"
    else
       cp "${asset_dir}"/*.yaml "${config_image_dir}"
    fi

    # Create the unconfigured ignition and include it in an ISO
    "${openshift_install}" --dir="${asset_dir}" --log-level=debug agent create cluster-manifests

    # Remove any static networking configuration from unconfigured so that config-image sets it
    rm -f "${asset_dir}/cluster-manifests/nmstateconfig.yaml"
    rm "${asset_dir}/.openshift_install_state.json"

    "${openshift_install}" --dir="${asset_dir}" --log-level=debug agent create unconfigured-ignition
    base_iso_url=$(oc adm release info --registry-config "$PULL_SECRET_FILE" --image-for=machine-os-images --insecure=true "$OPENSHIFT_RELEASE_IMAGE")
    mkdir -p "$HOME/.cache/agent/image_cache"
    oc image extract --path "/coreos/coreos-${ARCH}.iso":"$HOME/.cache/agent/image_cache" --registry-config "$PULL_SECRET_FILE" --confirm "$base_iso_url"
    local agent_iso_abs_path
    agent_iso_abs_path="$(realpath "${OCP_DIR}")"
    podman run --pull=newer --privileged --rm -v /run/udev:/run/udev -v "${agent_iso_abs_path}:${agent_iso_abs_path}" -v "$HOME/.cache/agent/image_cache/:$HOME/.cache/agent/image_cache/" quay.io/coreos/coreos-installer:release iso ignition embed -f -i "${agent_iso_abs_path}/unconfigured-agent.ign" -o "${agent_iso_abs_path}/agent.iso" "$HOME/.cache/agent/image_cache/coreos-${ARCH}.iso"

    if [ "${AGENT_APPLIANCE_HOTPLUG}" != true ]; then
        create_config_image
    fi
}

function create_config_image() {

    # Copy any extra manifests
    if [ -d "$EXTRA_MANIFESTS_PATH" ]; then
        cp -r "$EXTRA_MANIFESTS_PATH" "${config_image_dir}"
    fi

    "${openshift_install}" --log-level=debug --dir="${config_image_dir}" agent create config-image

    # Copy the auth files to OCP_DIR so wait-for command can access it
    cp -r "${config_image_dir}/auth" "${asset_dir}"
}


function set_device_config_image() {

    for (( n=0; n<${2}; n++ ))
    do
        name=${CLUSTER_NAME}_${1}_${n}
        sudo virsh change-media --domain "${name}" --path "${config_image_drive}" --source "${PWD}/${config_image_dir}/agentconfig.noarch.iso" --live --update
    done
}

function set_file_acl() {
  # This is required to allow qemu opening the disk image
  if [ "${OPENSHIFT_CI}" == true ]; then
    setfacl -m u:qemu:rx /root
  fi
}

function get_agent_iso() {
    local agent_iso="${OCP_DIR}/agent.${ARCH}.iso"
    if [ ! -f "${agent_iso}" ] && [ -f "${OCP_DIR}/agent.iso" ]; then
        agent_iso="${OCP_DIR}/agent.iso"
    fi
    echo "${agent_iso}"
}

function get_agent_iso_no_registry() {
    local base_dir=$SCRIPTDIR/$OCP_DIR
    local iso_name="agent-ove.${ARCH}.iso"
    local agent_iso_no_registry
    agent_iso_no_registry=$(find "$base_dir" -type f -name "$iso_name" 2>/dev/null | head -n 1)
    if [ -z "$agent_iso_no_registry" ]; then
      echo "Error: No agent OVE ISO found matching ${iso_name} in ${base_dir}" >&2
      exit 1
    fi
    echo "${agent_iso_no_registry}"
}

function attach_agent_iso() {

    set_file_acl

    agent_iso=$(get_agent_iso)

    for (( n=0; n<${2}; n++ ))
    do
        name=${CLUSTER_NAME}_${1}_${n}
        sudo virt-xml "${name}" --add-device --disk "${agent_iso}",device=cdrom,target.dev=sdc,target.bus=${CDROM_BUS}
	if [ "${AGENT_USE_APPLIANCE_MODEL}" == true ]; then
	    if [ "${AGENT_APPLIANCE_HOTPLUG}" == true ]; then
                # Add the device with no image. It will be added later using change-media when config-drive is created
                sudo virt-xml "${name}" --add-device --disk device=cdrom,target.dev="${config_image_drive}",target.bus=${CDROM_BUS}
	    else
	        sudo virt-xml "${name}" --add-device --disk "${config_image_dir}/agentconfig.noarch.iso,device=cdrom,target.dev=${config_image_drive},target.bus=${CDROM_BUS}"
	    fi
        fi
        sudo virt-xml "${name}" --edit target=sda --disk="boot_order=1"
        sudo virt-xml "${name}" --edit target=sdc --disk="boot_order=2" --start
    done

}

function redfish_curl() {
    local user="$1" password="$2" url="$3"
    shift 3
    # Write each attempt to a temp file: a retried request whose first attempt
    # failed mid-transfer would otherwise concatenate partial and complete
    # responses on stdout, breaking the jq consumers of this output.
    local out
    out=$(mktemp)
    if curl -sf --retry 3 --retry-delay 5 --retry-all-errors -o "${out}" \
            -u "${user}":"${password}" -k -H 'Content-Type: application/json' "$url" "$@"; then
        cat "${out}"
        rm -f "${out}"
    else
        rm -f "${out}"
        return 1
    fi
}

# iLO returns 400 when the requested reset transition already happened
# (e.g. a replayed request after a lost response); it does not re-execute
# the action. Verify the resulting power state instead of failing on the
# rejected replay.
function redfish_reset() {
    local user="$1" password="$2" systemurl="$3" reset_type="$4" want_state="$5"
    if ! redfish_curl "$user" "$password" "$systemurl/Actions/ComputerSystem.Reset" \
            -d "{\"ResetType\": \"${reset_type}\"}"; then
        local current_state
        current_state=$(redfish_curl "$user" "$password" "$systemurl" | jq -r .PowerState)
        [[ "${current_state}" == "${want_state}" ]] || return 1
    fi
}

# Mounts the agent ISO via Redfish VirtualMedia on each baremetal node.
# Currently tested on HPE iLO; other vendors may need Ironic's boot interface
# for vendor-specific VirtualMedia quirks.
function mount_agent_iso_baremetal() {
    local iso_url="${AGENT_BAREMETAL_ISO_SERVER}"
    local total_nodes
    total_nodes=$(jq '.nodes | length' "$NODES_FILE")

    for (( i=0; i < total_nodes; i++ )); do
        local address user password scheme system systemurl bmc_base
        address=$(jq -r ".nodes[$i].driver_info.address" "$NODES_FILE")
        user=$(jq -r ".nodes[$i].driver_info.username" "$NODES_FILE")
        password=$(jq -r ".nodes[$i].driver_info.password" "$NODES_FILE")
        local node_name
        node_name=$(jq -r ".nodes[$i].name" "$NODES_FILE")

        if [[ ! $address =~ ^(redfish.*://)(.*)$ ]]; then
            echo "ERROR: Unsupported BMC protocol for node $i ($address) — Redfish required"
            exit 1
        fi
        scheme="https://"
        system="${BASH_REMATCH[2]}"
        if [[ ${BASH_REMATCH[1]} =~ http: ]]; then
            scheme="http://"
        fi
        systemurl="${scheme}${system}"
        bmc_base="${scheme}${system%%/*}"

        # VirtualMedia via Managers — deprecated in Redfish spec, but required on HPE iLO.
        local manager_id vmedia_uri cd_slot
        manager_id=$(redfish_curl "$user" "$password" "${bmc_base}/redfish/v1/Managers" | jq -r '.Members[0]."@odata.id"')
        vmedia_uri="${bmc_base}${manager_id}/VirtualMedia"
        cd_slot=$(redfish_curl "$user" "$password" "$vmedia_uri" | jq -r '.Members[] | select(."@odata.id" | test("[Cc][Dd]|[Dd][Vv][Dd]|2")) | ."@odata.id"' | head -1)

        if [[ -z "$cd_slot" ]]; then
            cd_slot=$(redfish_curl "$user" "$password" "$vmedia_uri" | jq -r '.Members[1]."@odata.id"')
        fi

        local current_image
        current_image=$(redfish_curl "$user" "$password" "${bmc_base}${cd_slot}" | jq -r '.Inserted // false')
        if [[ "$current_image" == "true" ]]; then
            echo "Ejecting existing VirtualMedia from ${node_name}..."
            redfish_curl "$user" "$password" "${bmc_base}${cd_slot}/Actions/VirtualMedia.EjectMedia" \
                -d '{}' || true
            sleep 2
        fi

        echo "Mounting ISO on ${node_name} via ${cd_slot}..."
        redfish_curl "$user" "$password" "${bmc_base}${cd_slot}/Actions/VirtualMedia.InsertMedia" \
            -d "{\"Image\": \"${iso_url}\", \"Inserted\": true, \"WriteProtected\": true}"

        local inserted
        inserted=$(redfish_curl "$user" "$password" "${bmc_base}${cd_slot}" | jq -r '.Inserted')
        if [[ "$inserted" != "true" ]]; then
            echo "WARNING: VirtualMedia reports Inserted=${inserted} for ${node_name}"
        fi

        # iLO rejects boot-settings changes while the host is in POST:
        # force the node off first so the PATCH below is accepted.
        local power_state
        power_state=$(redfish_curl "$user" "$password" "$systemurl" | jq -r .PowerState)
        if [[ "$power_state" != "Off" ]]; then
            redfish_reset "$user" "$password" "$systemurl" ForceOff Off
            sleep 5
        fi

        redfish_curl "$user" "$password" "$systemurl" -X PATCH \
            -d '{"Boot": {"BootSourceOverrideTarget": "Cd", "BootSourceOverrideEnabled": "Once"}}'

        # Power on (ForceRestart is rejected by iLO when the system is off)
        redfish_reset "$user" "$password" "$systemurl" On On

        echo "Node ${node_name} booting from ISO"
    done
}

function eject_agent_iso_baremetal() {
    local total_nodes
    total_nodes=$(jq '.nodes | length' "$NODES_FILE")

    for (( i=0; i < total_nodes; i++ )); do
        local address user password scheme system bmc_base
        address=$(jq -r ".nodes[$i].driver_info.address" "$NODES_FILE")
        user=$(jq -r ".nodes[$i].driver_info.username" "$NODES_FILE")
        password=$(jq -r ".nodes[$i].driver_info.password" "$NODES_FILE")
        local node_name
        node_name=$(jq -r ".nodes[$i].name" "$NODES_FILE")

        if [[ ! $address =~ ^(redfish.*://)(.*)$ ]]; then
            continue
        fi
        scheme="https://"
        system="${BASH_REMATCH[2]}"
        if [[ ${BASH_REMATCH[1]} =~ http: ]]; then
            scheme="http://"
        fi
        bmc_base="${scheme}${system%%/*}"

        # VirtualMedia via Managers — see mount_agent_iso_baremetal().
        local manager_id vmedia_uri cd_slot
        manager_id=$(redfish_curl "$user" "$password" "${bmc_base}/redfish/v1/Managers" | jq -r '.Members[0]."@odata.id"')
        vmedia_uri="${bmc_base}${manager_id}/VirtualMedia"
        cd_slot=$(redfish_curl "$user" "$password" "$vmedia_uri" | jq -r '.Members[] | select(."@odata.id" | test("[Cc][Dd]|[Dd][Vv][Dd]|2")) | ."@odata.id"' | head -1)

        if [[ -z "$cd_slot" ]]; then
            cd_slot=$(redfish_curl "$user" "$password" "$vmedia_uri" | jq -r '.Members[1]."@odata.id"')
        fi

        echo "Ejecting ISO from ${node_name}..."
        redfish_curl "$user" "$password" "${bmc_base}${cd_slot}/Actions/VirtualMedia.EjectMedia" -d '{}' || true
    done
}

function attach_appliance_diskimage() {
    set_file_acl

    local config_image_drive="sdd"
    local appliance_disk_image="${OCP_DIR}/appliance.raw"

    for (( n=0; n<${2}; n++ ))
    do
        name=${CLUSTER_NAME}_${1}_${n}
        disk_image=${appliance_disk_image}_${1}_${n}

        # Every node needs a copy of the appliance disk image
        sudo cp "${appliance_disk_image}" "${disk_image}"

        # Attach the appliance disk image and the config ISO 
        sudo virt-xml "${name}" --remove-device --disk all
        sudo virt-xml "${name}" --add-device --disk "${disk_image}",device=disk,target.dev=sda
        sudo virt-xml "${name}" --add-device --disk "${config_image_dir}/agentconfig.noarch.iso,device=cdrom,target.dev=${config_image_drive},target.bus=${CDROM_BUS}"

        # Boot machine from the appliance disk image
        sudo virt-xml "${name}" --edit target=sda --disk="boot_order=1" --start
    done
}

function attach_agent_iso_no_registry() {
    set_file_acl

    agent_iso_no_registry=$(get_agent_iso_no_registry)

    for (( n=0; n<${2}; n++ ))
    do
        name=${CLUSTER_NAME}_${1}_${n}
        sudo virt-xml "${name}" --add-device --disk "${agent_iso_no_registry}",device=cdrom,target.dev=sdc,target.bus=${CDROM_BUS}
        sudo virt-xml "${name}" --edit target=sda --disk="boot_order=1"
        sudo virt-xml "${name}" --edit target=sdc --disk="boot_order=2" --start
    done
}

function eject_agent_iso() {
    for (( n=0; n<${2}; n++ ))
    do
        name=${CLUSTER_NAME}_${1}_${n}
        sudo virsh change-media "${name}" sdc --eject --live
    done
}

function automate_rendezvousIP_selection(){
  for (( n=0; n<${2}; n++ ))
    do
        name=${CLUSTER_NAME}_${1}_${n}
        # Take screenshots of console before running the automation that configures the rendezvousIP. 
        # The screenshot may help us see if agent-tui has reached the expected success state.
        sudo virsh screenshot "$name" "${OCP_DIR}/${name}_console_screenshot_before_automation_configures_rendezvousIP.ppm"

        ./agent/e2e/agent-tui/automate-no-registry-agent-tui.sh "$name"

         # Take screenshot of the console after running the automation that configures the rendezvousIP.
         sudo virsh screenshot "$name" "${OCP_DIR}/${name}_console_screenshot_after_automation_configures_rendezvousIP.ppm"
        echo "Finished configuring the rendezvousIP via agent-tui for $name"
    done
}

function hostname_format_for_node_type(){
  case "$1" in
    master) echo "$MASTER_HOSTNAME_FORMAT" ;;
    worker) echo "$WORKER_HOSTNAME_FORMAT" ;;
    arbiter) echo "$ARBITER_HOSTNAME_FORMAT" ;;
  esac
}

# Configuration step of the 'agent_tui_static_ip' test case: drive the agent TUI to
# assign a static IP and hostname to each node of the given type. The static
# IPs are derived from staticIPForNode (see agent/common.sh).
function test_case_do_agent_tui_static_ip(){
  local node_type=$1
  local node_count=$2

  local hostname_format
  hostname_format="$(hostname_format_for_node_type "$node_type")"

  for (( n=0; n<node_count; n++ ))
    do
        name=${CLUSTER_NAME}_${node_type}_${n}
        node_ip="$(staticIPForNode "$node_type" "$n")"
        # shellcheck disable=SC2059
        node_hostname="$(printf "$hostname_format" "$n")"

        sudo virsh screenshot "$name" "${OCP_DIR}/${name}_console_screenshot_before_static_networking.ppm"

        echo "Configuring static IP ${node_ip} and hostname ${node_hostname} on ${name}"
        ./agent/e2e/agent-tui/test-static-ip.sh "$name" "$node_ip" "$node_hostname"

        sudo virsh screenshot "$name" "${OCP_DIR}/${name}_console_screenshot_after_static_networking.ppm"
        echo "Finished configuring static networking for $name"
    done
}

# Verification step of the 'agent_tui_static_ip' test case: confirm each node of the given
# type is reachable at the static IP it was assigned via the agent TUI, and that
# its hostname was applied. Exits non-zero if any node fails verification.
function test_case_verify_agent_tui_static_ip(){
  local node_type=$1
  local node_count=$2

  local hostname_format
  hostname_format="$(hostname_format_for_node_type "$node_type")"

  for (( n=0; n<node_count; n++ ))
    do
        node_ip="$(staticIPForNode "$node_type" "$n")"
        # shellcheck disable=SC2059
        expected_hostname="$(printf "$hostname_format" "$n")"

        echo "Verifying ${node_type}-${n} is reachable at static IP ${node_ip} with hostname ${expected_hostname}"

        # The UI reports the console URL as soon as it is available, but the
        # nodes are still rebooting and finalizing (applying the static IP via
        # coreos-installer --copy-network) at that point, so the static IP is not
        # immediately reachable. Retry until the node comes up before failing.
        local actual_hostname=""
        local retries=10   # up to ~5 min at 30s interval
        local i
        for (( i=1; i<=retries; i++ )); do
            if actual_hostname=$(${SSH} "core@${node_ip}" hostname 2>/dev/null) && [[ -n "${actual_hostname}" ]]; then
                break
            fi
            actual_hostname=""
            echo "Waiting for ${node_type}-${n} to be reachable at ${node_ip} (attempt ${i}/${retries})"
            sleep 30
        done

        if [[ -z "${actual_hostname}" ]]; then
            echo "ERROR: agent_tui_static_ip test case failed - could not ssh to ${node_type}-${n} at static IP ${node_ip}"
            return 1
        fi
        # Compare the short hostname (strip any domain suffix)
        if [[ "${actual_hostname%%.*}" != "${expected_hostname}" ]]; then
            echo "ERROR: agent_tui_static_ip test case failed - node at ${node_ip} has hostname '${actual_hostname}', expected '${expected_hostname}'"
            return 1
        fi
        echo "Verified ${node_type}-${n}: reachable at ${node_ip} with hostname ${expected_hostname}"
    done
}

function check_assisted_install_UI(){
  local rendezvousIP
  rendezvousIP=$(getRendezvousIP)
  local url
  url="http://$(wrap_if_ipv6 "${rendezvousIP}"):3001"
  while true; do
    if curl -s -o /dev/null -w "%{http_code}" "$url" | grep -q "^200$"; then
      echo "Assisted install UI is up: $url"
      break
    else
      echo "Assisted install UI not ready, retrying in 30 seconds..."
      sleep 30
    fi
  done
}

function wait_for_hosts_installed() {
    local rendezvousIP
    rendezvousIP=$(getRendezvousIP)
    local base_url="http://$(wrap_if_ipv6 "${rendezvousIP}"):3001"
    local clusters_url="${base_url}/api/assisted-install/v2/clusters"
    local expected_hosts=$(( NUM_MASTERS + NUM_WORKERS + NUM_ARBITERS ))
    local max_attempts=120
    local sleep_seconds=30
    local cluster_id=""

    echo "aarch64: waiting for all ${expected_hosts} hosts to reach 'installed' status before ejecting CDROM..."

    set +x
    for (( attempt=1; attempt<=max_attempts; attempt++ )); do
        if [[ -z "${cluster_id}" ]]; then
            cluster_id=$(curl -s -f "${clusters_url}" 2>/dev/null | jq -r '.[0].id // empty' 2>/dev/null) || true
            if [[ -z "${cluster_id}" ]]; then
                echo "  Attempt ${attempt}/${max_attempts}: assisted-service API not ready, retrying in ${sleep_seconds}s..."
                sleep "${sleep_seconds}"
                continue
            fi
        fi

        local hosts_url="${clusters_url}/${cluster_id}/hosts"
        local hosts_json
        hosts_json=$(curl -s -f "${hosts_url}" 2>/dev/null) || true

        if [[ -z "${hosts_json}" ]]; then
            echo "  Attempt ${attempt}/${max_attempts}: could not reach hosts endpoint, retrying in ${sleep_seconds}s..."
            sleep "${sleep_seconds}"
            continue
        fi

        local statuses
        statuses=$(echo "${hosts_json}" | jq -r '[.[].status] | join(",")' 2>/dev/null) || true

        local error_count
        error_count=$(echo "${hosts_json}" | jq '[.[].status | select(. == "error" or . == "cancelled")] | length' 2>/dev/null) || true
        if [[ "${error_count}" -gt 0 ]]; then
            set -x
            echo "ERROR: ${error_count} host(s) in error/cancelled state. Statuses: ${statuses}"
            return 1
        fi

        local installed_count
        installed_count=$(echo "${hosts_json}" | jq '[.[].status | select(. == "installed")] | length' 2>/dev/null) || true

        echo "  Attempt ${attempt}/${max_attempts}: ${installed_count:-0}/${expected_hosts} hosts installed (statuses: ${statuses:-unknown})"

        if [[ "${installed_count}" -eq "${expected_hosts}" ]]; then
            set -x
            echo "aarch64: all ${expected_hosts} hosts have reached 'installed' status"
            return 0
        fi

        sleep "${sleep_seconds}"
    done

    set -x
    echo "ERROR: timed out after $((max_attempts * sleep_seconds / 60)) minutes waiting for hosts to reach 'installed' status"
    return 1
}

function get_node0_ip() {
  if [[ "${NODES_PLATFORM}" == "baremetal" ]]; then
    echo "${AGENT_BAREMETAL_IPS%%,*}"
    return
  fi
  # shellcheck disable=SC2059
  node0_name=$(printf "${MASTER_HOSTNAME_FORMAT}" 0)
  node0_ip=$(sudo virsh net-dumpxml ostestbm | xmllint --xpath "string(//dns[*]/host/hostname[. = '${node0_name}']/../@ip)" -)
  echo "${node0_ip}"
}

function force_mirror_disconnect() {

  # Set a bogus entry in /etc/hosts on all masters to force the local mirror to be used
  node0_ip=$(get_node0_ip)
  ssh_opts=(-o 'StrictHostKeyChecking=no' -q "core@${node0_ip}")

  for (( n=0; n < NUM_MASTERS; n++ ))
  do
     # shellcheck disable=SC2059
     node_name=$(printf "${MASTER_HOSTNAME_FORMAT}" $n)
     node_ip=$(sudo virsh net-dumpxml ostestbm | xmllint --xpath "string(//dns[*]/host/hostname[. = '${node_name}']/../@ip)" -)
     ssh_opts=(-o 'StrictHostKeyChecking=no' -q "core@${node_ip}")

     until ssh "${ssh_opts[@]}" "[[ -f /etc/hosts ]]"
     do
       echo "Waiting for $node_name to set remote host disconnect "
       sleep 30s;
     done

     # Set a bogus entry in /etc/hosts to break remote access
     ssh "${ssh_opts[@]}" "echo '125.12.15.15 quay.io' | sudo tee -a /etc/hosts "
     ssh "${ssh_opts[@]}" "echo '125.12.15.16 registry.ci.openshift.org' | sudo tee -a /etc/hosts "
  done

}

function disable_automated_installation() {
  local agent_iso_abs_path ign_temp_path
  agent_iso_abs_path="$(realpath "${OCP_DIR}/agent.${ARCH}.iso")"
  ign_temp_path="$(mktemp --directory)"
  _tmpfiles="$_tmpfiles $ign_temp_path"
  echo "Extracting ISO ignition..."
  podman run --pull=newer --privileged --rm -v /run/udev:/run/udev -v "${agent_iso_abs_path}:/data/agent.iso" -w /data  quay.io/coreos/coreos-installer:release iso ignition show agent.iso > "${ign_temp_path}/iso.ign"

  echo "disabling automated installation systemd services..."
  jq --compact-output --argjson filterlist '["apply-host-config.service", "create-cluster-and-infraenv.service", "install-status.service", "set-hostname.service", "start-cluster-installation.service"]' \
    'walk( . as $i | if type == "object" and has("enabled") and any($filterlist[]; . == $i.name) then .enabled = false else . end)' < "${ign_temp_path}/iso.ign" > "${ign_temp_path}/disabled_automation.ign"

  echo "Embedding merged ignition..."
  podman run --privileged --rm -v /run/udev:/run/udev -v "${agent_iso_abs_path}:/data/agent.iso" -v "${ign_temp_path}/disabled_automation.ign:/data/disabled_automation.ign" -w /data  quay.io/coreos/coreos-installer:release iso ignition embed -f -i disabled_automation.ign agent.iso
}

function enable_assisted_service_ui() {
  if [[ "${IP_STACK}" = "v6" ]]; then
       echo "In a disconnected environment the assisted-installer GUI cannot be enabled"
       return
  fi
  node0_ip=$(get_node0_ip)
  ssh_opts=(-o 'StrictHostKeyChecking=no' -o 'UserKnownHostsFile=/dev/null' -q "core@${node0_ip}")

  until ssh "${ssh_opts[@]}" "[[ -f /run/assisted-service-pod.pod-id ]]"
  do
    echo "Waiting for node0"
    sleep 5s;
  done

  ssh "${ssh_opts[@]}" "sudo /usr/bin/podman run -d --name=assisted-ui --pod-id-file=/run/assisted-service-pod.pod-id quay.io/edge-infrastructure/assisted-installer-ui:latest"
}

function wait_for_cluster_ready() {
  local openshift_install
  openshift_install="$(realpath "${OCP_DIR}/openshift-install")"
  local dir="${OCP_DIR}"
  if [[ "${AGENT_USE_APPLIANCE_MODEL}" == true || "${AGENT_E2E_TEST_BOOT_MODE}" == "DISKIMAGE" ]]; then
     dir="${config_image_dir}"
  fi
  if ! "${openshift_install}" --dir="${dir}" --log-level=debug agent wait-for bootstrap-complete; then
      exit 1
  fi

  if [ "${AGENT_WAIT_FOR_INSTALL_COMPLETE}" == "false" ]; then
      echo "Skipping agent wait-for install-complete"
      exit 0
  fi

  echo "Waiting for cluster ready... "
  "${openshift_install}" --dir="${dir}" --log-level=debug agent wait-for install-complete 2>&1 | grep --line-buffered -v 'password'
  if [ "${PIPESTATUS[0]}" != 0 ]; then
      exit 1
  fi
  echo "Cluster is ready!"
}

function mce_prepare_postinstallation_manifests() {
  local mceManifests=$1

  # Copy all the manifests required after the installation completed
  cp "${SCRIPTDIR}"/agent/mce/agent_mce_1*.yaml "${mceManifests}"

  # Render the cluster image set template
  local clusterImageSetTemplate=${mceManifests}/agent_mce_1_04_clusterimageset.yaml
  local version releaseImage
  version="$(openshift_version "${OCP_DIR}")"
  releaseImage=$(getReleaseImage)

  sed -i "s/<version>/${version}/g" "${clusterImageSetTemplate}"
  sed -i "s/<releaseImage>/${releaseImage//\//\\/}/g" "${clusterImageSetTemplate}"
}

function mce_apply_postinstallation_manifests() {
  local mceManifests=$1

  wait_for_crd "localvolumes.local.storage.openshift.io"
  apply_manifest "$mceManifests/agent_mce_1_01_localvolumes.yaml"
  oc wait localvolume -n openshift-local-storage assisted-service --for condition=Available --timeout 10m || exit 1

  wait_for_crd "multiclusterengines.multicluster.openshift.io"
  apply_manifest "$mceManifests/agent_mce_1_02_mce.yaml"

  wait_for_crd "agentserviceconfigs.agent-install.openshift.io"
  apply_manifest "$mceManifests/agent_mce_1_03_agentserviceconfig.yaml"

  wait_for_crd "clusterimagesets.hive.openshift.io"
  apply_manifest "$mceManifests/agent_mce_1_04_clusterimageset.yaml"

  apply_manifest "$mceManifests/agent_mce_1_05_autoimport.yaml"
  oc wait -n multicluster-engine managedclusters local-cluster --for condition=ManagedClusterJoined=True --timeout 10m || exit 1

  echo "MCE deployment completed"
}

function mce_complete_deployment() {
  local mceManifests="${OCP_DIR}/mce"
  mkdir -p "${mceManifests}"

  mce_prepare_postinstallation_manifests "${mceManifests}"
  mce_apply_postinstallation_manifests "${mceManifests}"
}

# Configuration step of the 'bad_dns' test case: wait for the nodes to reach the
# agent-tui check screen (failing because of the bad DNS record injected into
# agent-config.yaml), then fix the DNS on master-0 via agent-tui so the
# installation can proceed.
function test_case_do_bad_dns() {
    # wait 5 minutes for VMs to load and arrive at agent-tui check screen
    echo "Running test scenario: bad DNS record(s) in agent-config.yaml"
    echo "Waiting for 5 mins to arrive at agent-tui check screen"
    sleep 300

    # Take screenshots of console before fixing DNS. The screenshot may help us see if
    # agent-tui has reached the expected failure state.
    name=${CLUSTER_NAME}_master_0
    sudo virsh screenshot "$name" "${OCP_DIR}/${name}_console_screenshot_before_dns_fix.ppm"

    echo "Fixing DNS through agent-tui"
    # call script to fix DNS IP address on master-0
    local version
    version="$(openshift_version "${OCP_DIR}")"
    ./agent/e2e/agent-tui/test-fix-wrong-dns.sh "$PROVISIONING_HOST_EXTERNAL_IP" "$version"

    # Take screenshot of the console after fixing DNS to see if the agent_tui
    # has exited.
    sudo virsh screenshot "$name" "${OCP_DIR}/${name}_console_screenshot_after_dns_fix.ppm"

    echo "Finished fixing DNS through agent-tui"
}

function run_agent_test_cases() {
  if has_agent_test_case bad_dns; then
    test_case_do_bad_dns
  fi
}

# Setup the environment to allow iPXE booting, by reusing libvirt native features
# to configure dnsmaq tftp server and pxe boot file
function setup_pxe_boot() {
    mkdir -p "${BOOT_SERVER_DIR}"

    # Configure the DHCP options for PXE, based on the network type
    # shellcheck disable=SC2024
    sudo virsh net-dumpxml "${BAREMETAL_NETWORK_NAME}" > "${WORKING_DIR}/${BAREMETAL_NETWORK_NAME}"

    local DHCP_PXE_OPTS="dhcp-boot=${BOOT_SERVER_URL}/${PXE_BOOT_FILE}"
    if [[ "${IP_STACK}" = "v6" ]]; then
      DHCP_PXE_OPTS="dhcp-option=option6:bootfile-url,${BOOT_SERVER_URL}/${PXE_BOOT_FILE}"
    fi
    sudo sed -i "/<\/dnsmasq:options>/i   <dnsmasq:option value='${DHCP_PXE_OPTS}'/>" "${WORKING_DIR}/${BAREMETAL_NETWORK_NAME}"
    
    sudo virsh net-define "${WORKING_DIR}/${BAREMETAL_NETWORK_NAME}"
    sudo virsh net-destroy "${BAREMETAL_NETWORK_NAME}"
    sudo virsh net-start "${BAREMETAL_NETWORK_NAME}"

    setup_boot_server
}

# Set up a local http server for files needed for PXE or minimal ISO
function setup_boot_server() {
    boot_artifacts_dir=${SCRIPTDIR}/${OCP_DIR}/boot-artifacts
    if [[ -d ${boot_artifacts_dir} ]] && [[ "$(ls -A "${boot_artifacts_dir}")" ]]; then
    # Copy the generated artifacts to the http server location
        cp "${boot_artifacts_dir}"/* "${BOOT_SERVER_DIR}"
    fi

    # Run a local http server to provide the necessary artifacts
    echo "package main; import (\"net/http\"); func main() { http.Handle(\"/\", http.FileServer(http.Dir(\"${BOOT_SERVER_DIR}\"))); if err := http.ListenAndServe(\":${AGENT_BOOT_SERVER_PORT}\", nil); err != nil { panic(err) } }" > "${BOOT_SERVER_DIR}/agentpxeserver.go"
    nohup go run "${BOOT_SERVER_DIR}/agentpxeserver.go" > "${BOOT_SERVER_DIR}/agentpxeserver.log" 2>&1 &
}

# Configure the instances for PXE booting
function agent_pxe_boot() {
    for (( n=0; n<${2}; n++ ))
      do
          name=${CLUSTER_NAME}_${1}_${n}
          sudo virt-xml "${name}" --edit target=sda --disk="boot_order=1"
          sudo virt-xml "${name}" --edit source="${BAREMETAL_NETWORK_NAME}" --network="boot_order=2" --start
      done
}

# Configure the instances for booting off an iSCSI disk
function agent_setup_iscsi_boot() {
    set_file_acl

    # The boot server is started since iSCSI uses a similar mechanism to
    # retrieve the file for iSCSI boot
    mkdir -p "${BOOT_SERVER_DIR}"
    setup_boot_server

    # Start server iscsid
    sudo systemctl enable --now iscsid

    # Create the separate network used for iSCSI booting
    agent_create_iscsi_network
}

# Create the iscsi targets
function agent_iscsi_targets() {
    agent_iso=$(get_agent_iso)

    for (( n=0; n<${2}; n++ ))
      do
          # Note that name use for target must not have an underscore
          local name=${1}-${n}
          iscsi_disk=${SCRIPTDIR}/"iscsi-${name}"
          agent_create_iscsi_target "${name}" "${agent_iso}" "${iscsi_disk}"
          agent_create_iscsi_pxe_file "${BOOT_SERVER_DIR}"
      done
}

# Add the network to the domain and restart to boot the nodes
function agent_iscsi_update_nodes() {
    for (( n=0; n<${2}; n++ ))
      do
          local domain_name=${CLUSTER_NAME}_${1}_${n}
          local name=${1}-${n}

          agent_add_iscsi_network_to_domain "${domain_name}" "${name}" "${1}" "${n}"
          domain_running=$(sudo virsh list)
          if echo "${domain_running}" | grep -q "${domain_name}"; then
              sudo virsh destroy "${domain_name}"
          fi
          sudo virsh start "${domain_name}"
      done
}

function create_appliance() {
    local asset_dir
    asset_dir="$(realpath "${1}")"

    # Build appliance with `debug-base-ignition` flag for using the custom openshift-install
    # binary from assets directory.
    sudo podman run -it --rm --pull newer --privileged --net=host -v "${asset_dir}:/assets:Z" "${APPLIANCE_IMAGE}" build --debug-base-ignition
}

# scp a file with list of operators to the rendezvous node so that operators can be registered with assisted-service
function put_operator_file() {
  tmpoperatorfile=$(mktemp --tmpdir "operators--XXXXXXXXXX")
  _tmpfiles="$_tmpfiles $tmpoperatorfile"

  # get operator list from comma-separate string
  IFS=',' read -ra array <<< "${AGENT_OPERATORS}"
  for value in "${array[@]}"; do
    echo "- name: $value" >> "$tmpoperatorfile"
  done
  unset IFS

  node0_ip=$(get_node0_ip)
  ssh_opts=(-o 'StrictHostKeyChecking=no' -q "core@${node0_ip}")

  until ssh "${ssh_opts[@]}" "[[ -f /etc/hosts ]]"
  do
    echo "Waiting for rendezvous host at $node0_ip to be up in order to set operator file"
    sleep 30s;
  done

  scp "$tmpoperatorfile" "core@${node0_ip}:/home/core/operators.yaml"
  ssh "${ssh_opts[@]}" "sudo cp /home/core/operators.yaml /etc/assisted/manifests/."
}

if [[ "${AGENT_E2E_TEST_BOOT_MODE}" != "ISO_NO_REGISTRY" ]]; then
  asset_dir="${1:-${OCP_DIR}}"
  config_image_dir="${1:-${OCP_DIR}/configimage}"
  openshift_install="$(realpath "${OCP_DIR}/openshift-install")"
fi

case "${AGENT_E2E_TEST_BOOT_MODE}" in
  "ISO" )
    create_image "${asset_dir}" "${openshift_install}"
    if [[ "${AGENT_DISABLE_AUTOMATED:-}" == "true" ]]; then
      disable_automated_installation
    fi

    # When using minimal ISO with a mirror, set up an http server for boot artifacts,
    # which in this case will just be the rootfs
    if [[ "${AGENT_MINIMAL_ISO}" == "true" ]]; then
      if is_mirroring; then
         mkdir -p "${BOOT_SERVER_DIR}"
         setup_boot_server
      fi
    fi

    if [[ "${NODES_PLATFORM}" == "baremetal" ]]; then
        # Stage the ISO where AGENT_BAREMETAL_ISO_SERVER can serve it. The ISO is
        # generated under OCP_DIR (relative to dev-scripts), but the HTTP
        # server root may be elsewhere (e.g. WORKING_DIR under nginx).
        iso_file="${OCP_DIR}/agent.$(uname -m).iso"
        if [[ -f "$iso_file" ]]; then
            serve_dir="${WORKING_DIR}/${CLUSTER_NAME}"
            mkdir -p "$serve_dir"
            ln -sf "$(realpath "$iso_file")" "${serve_dir}/agent.$(uname -m).iso"
        fi
        mount_agent_iso_baremetal
    else
        attach_agent_iso master "$NUM_MASTERS"
        attach_agent_iso worker "$NUM_WORKERS"
        attach_agent_iso arbiter "$NUM_ARBITERS"

        if [[ "${ARCH}" == "aarch64" ]]; then
            wait_for_hosts_installed || echo "WARNING: proceeding with CDROM eject despite host status issues"
            eject_agent_iso master "$NUM_MASTERS"
            eject_agent_iso worker "$NUM_WORKERS"
            eject_agent_iso arbiter "$NUM_ARBITERS"
            echo "aarch64: CDROM media ejected from all VMs"
        fi
    fi

    ;;

  "PXE" )
    create_pxe_files "${asset_dir}" "${openshift_install}"
    setup_pxe_boot

    agent_pxe_boot master "$NUM_MASTERS"
    agent_pxe_boot worker "$NUM_WORKERS"
    agent_pxe_boot arbiter "$NUM_ARBITERS"
    ;;

  "ISCSI" )
    # TODO - check that MINIMAL_ISO is set
    create_image "${asset_dir}" "${openshift_install}"

    agent_setup_iscsi_boot

    agent_iscsi_targets master "$NUM_MASTERS"
    agent_iscsi_targets worker "$NUM_WORKERS"
    agent_iscsi_targets arbiter "$NUM_ARBITERS"

    # Update the nodes and restart
    agent_iscsi_update_nodes master "$NUM_MASTERS"
    agent_iscsi_update_nodes worker "$NUM_WORKERS"
    agent_iscsi_update_nodes arbiter "$NUM_ARBITERS"
    ;;

  "DISKIMAGE" )
    # Create the config ISO
    mkdir -p "${config_image_dir}"
    cp "${asset_dir}"/*.yaml "${config_image_dir}"
    create_config_image

    # Build disk image using openshift-appliance
    create_appliance "${asset_dir}"

    # Attach the diskimage to nodes
    attach_appliance_diskimage master "$NUM_MASTERS"
    attach_appliance_diskimage worker "$NUM_WORKERS"
    attach_appliance_diskimage arbiter "$NUM_ARBITERS"

    # Delete the unused appliance.raw file and cache/temp directories
    # (to avoid storage overconsumption on the CI machine)
    sudo rm -f "${OCP_DIR}/appliance.raw"
    sudo rm -rf "${OCP_DIR}/cache"
    sudo rm -rf "${OCP_DIR}/temp"
    ;;
  "ISO_NO_REGISTRY" )
    # Build an (OVE) image which does not need registry setup 
    # Run a script from agent-installer-utils which internally uses openshift-appliance
    asset_dir=$SCRIPTDIR/$OCP_DIR/iso_builder
    mkdir -p "${asset_dir}"

    if [[ -n "${AGENT_OVE_ISO_SOURCE}" ]]; then
      # A pre-built OVE ISO was provided - fetch it instead of building one locally.
      fetch_agent_iso_no_registry "${asset_dir}"
    else
      create_agent_iso_no_registry "${asset_dir}"

      if [[ "$AGENT_CLEANUP_ISO_BUILDER_CACHE_LOCAL_DEV" == "true" ]]; then
        # reclaim disk space by deleting unwanted cache, other files
        cleanup_diskspace_agent_iso_noregistry "${asset_dir}"
      fi

      # The local registry is only needed during the OVE ISO build.
      # Stop it before booting the nodes to prevent any accidental
      # dependency on the external registry during installation.
      if use_registry "podman"; then
        echo "Stopping the local registry before OVE installation"
        sudo podman stop registry
      fi      
    fi
 
    attach_agent_iso_no_registry master "$NUM_MASTERS"
    attach_agent_iso_no_registry worker "$NUM_WORKERS"
    attach_agent_iso_no_registry arbiter "$NUM_ARBITERS"

    echo "Waiting for 2 mins to arrive at agent-tui screen"
    sleep 120

    if [[ "${ARCH}" == "aarch64" ]]; then
        eject_agent_iso master "$NUM_MASTERS"
        eject_agent_iso worker "$NUM_WORKERS"
        eject_agent_iso arbiter "$NUM_ARBITERS"
        echo "aarch64: CDROM media ejected from all VMs"
    fi

    if has_agent_test_case agent_tui_static_ip; then
        # The agent_tui_static_ip test case configures IPv4 static addresses only.
        if [[ "${IP_STACK}" != "v4" ]]; then
            echo "ERROR: the 'agent_tui_static_ip' test case is only supported with IP_STACK=v4 (got '${IP_STACK}')"
            exit 1
        fi
        test_case_do_agent_tui_static_ip master "$NUM_MASTERS"
        test_case_do_agent_tui_static_ip worker "$NUM_WORKERS"
        test_case_do_agent_tui_static_ip arbiter "$NUM_ARBITERS"
    else
        automate_rendezvousIP_selection master "$NUM_MASTERS"
        automate_rendezvousIP_selection worker "$NUM_WORKERS"
        automate_rendezvousIP_selection arbiter "$NUM_ARBITERS"
    fi

    check_assisted_install_UI

    mkdir -p "$OCP_DIR/auth"
    rendezvousIP=$(getRendezvousIP)
    if [[ "${NUM_MASTERS}" -gt "1" ]]; then
    	get_vips
	fi
    # Simulate user actions as done on the webUI and start cluster installation
    ocp_dir_abs_path="$(realpath "${OCP_DIR}")"
    pushd agent/isobuilder/ui_driven_cluster_installation
    RENDEZVOUS_IP=$rendezvousIP OCP_DIR=$ocp_dir_abs_path INGRESS_VIPS=${INGRESS_VIPS:-} API_VIPS=${API_VIPS:-} go run main.go
    popd

    # Verification step of the 'agent_tui_static_ip' test case: now that
    # installation has completed, confirm each node came up with the static IP
    # and hostname that were configured via the agent TUI.
    if has_agent_test_case agent_tui_static_ip; then
        echo "Running test scenario: verify static IPs configured via agent-tui"
        test_case_verify_agent_tui_static_ip master "$NUM_MASTERS"
        test_case_verify_agent_tui_static_ip worker "$NUM_WORKERS"
        test_case_verify_agent_tui_static_ip arbiter "$NUM_ARBITERS"
        echo "Finished verifying static networking on all nodes"
    fi

    if has_agent_test_case verify_static_ips; then
        run_verify_static_ips || exit 1
    fi

    exit 0
    ;;
esac

if [ ! -z "${AGENT_TEST_CASES:-}" ]; then
  run_agent_test_cases
fi

if [ ! -z "${AGENT_ENABLE_GUI:-}" ]; then
  enable_assisted_service_ui
fi

if [[ "${AGENT_USE_APPLIANCE_MODEL}" == true ]] && [[ "${AGENT_APPLIANCE_HOTPLUG}" == true ]]; then

    # Wait for user input before creating config-image and mounting it to continue installation
    set +x
    config_image_msg="An unconfigured ISO has been installed on the hosts. Press any key to build a config-image and mount it to continue installation."
    echo -e "\n"
    read -r -n 1 -p "${config_image_msg}" _input
    set -x

    create_config_image

    set_device_config_image master "$NUM_MASTERS"
    set_device_config_image worker "$NUM_WORKERS"
fi

if [[ ! -z $AGENT_OPERATORS ]]; then
    put_operator_file
fi


wait_for_cluster_ready

if has_agent_test_case verify_static_ips; then
    run_verify_static_ips || exit 1
fi

if [[ "${NODES_PLATFORM}" == "baremetal" ]]; then
    eject_agent_iso_baremetal
fi

if [ ! -z "${AGENT_DEPLOY_MCE}" ]; then
  mce_complete_deployment
fi

# e2e test configuration

# Configure storage for the image registry
oc patch configs.imageregistry.operator.openshift.io \
    cluster --type merge --patch '{"spec":{"storage":{"emptyDir":{}},"managementState":"Managed"}}'

if [[ ! -z "${ENABLE_LOCAL_REGISTRY}" ]]; then        
    # Configure tools image registry and cluster samples operator 
    # when local image stream is enabled. These are basically to run CI tests
    # depend on tools image.
    add_local_certificate_as_trusted
fi

# Marketplace operators could not pull their images via internet
# and stays degraded in disconnected.
# This is the suggested way in
# https://docs.openshift.com/container-platform/4.9/operators/admin/olm-managing-custom-catalogs.html#olm-restricted-networks-operatorhub_olm-managing-custom-catalogs
if [[ -n "${MIRROR_IMAGES}" && "${MIRROR_IMAGES,,}" != "false" ]]; then
  oc patch OperatorHub cluster --type json \
      -p '[{"op": "add", "path": "/spec/disableAllDefaultSources", "value": true}]'
fi
