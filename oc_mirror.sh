#!/usr/bin/env bash
set -euxo pipefail

# Utility functions to create a local mirror registry using 'mirror-registry' and mirror
# a release using 'oc mirror'

function add_auth_to_pull_secret() {

   quay_auths=$1

   tmpauthfile=$(mktemp --tmpdir "quayauth--XXXXXXXXXX")
   _tmpfiles="$_tmpfiles $tmpauthfile"

   cat > "${tmpauthfile}" << EOF
{
  "auths": {
    "${LOCAL_REGISTRY_DNS_NAME}:${LOCAL_REGISTRY_PORT}": {
      "auth": "$quay_auths"
    }
  }
}
EOF

   cp "${tmpauthfile}" "${REGISTRY_CREDS}"
}

function update_docker_config() {

   if ! mkdir -p "$(dirname "${DOCKER_CONFIG_FILE}")"; then
      return 1
   fi
   if [[ -f ${DOCKER_CONFIG_FILE} ]]; then
      if ! cp "${DOCKER_CONFIG_FILE}" "${DOCKER_CONFIG_FILE}.old"; then
         return 1
      fi
   fi
   if ! cp "${PULL_SECRET_FILE}" "${DOCKER_CONFIG_FILE}"; then
      return 1
   fi

   # oc-mirror --v2 uses the podman auth store as its primary credential source,
   # ignoring --authfile for source registry auth. Explicitly refresh the CI registry
   # login so the podman auth store has fresh credentials.
   local ci_token ci_user ci_password
   set +x
   ci_token=$(jq -r '.auths["registry.ci.openshift.org"].auth // ""' "${PULL_SECRET_FILE}" | base64 -d 2>/dev/null) || ci_token=""
   ci_user=$(echo "$ci_token" | cut -d: -f1)
   ci_password=$(echo "$ci_token" | cut -d: -f2-)
   podman login registry.ci.openshift.org --username "$ci_user" --password "$ci_password" 2>/dev/null || true
   set -x
   oc_mirror_credentials_staged=1
}

function setup_quay_mirror_registry() {

   if sudo podman container exists registry; then
     echo "The podman registry is currently running and will cause a conflict with quay registry. Run \"registry_cleanup.sh\" to remove podman registry."
     exit 1
   fi

   mkdir -p "${WORKING_DIR}/quay-install"
   pushd "${WORKING_DIR}/mirror-registry"

   set +x
   sudo ./mirror-registry install --quayHostname "${LOCAL_REGISTRY_DNS_NAME}:${LOCAL_REGISTRY_PORT}" --quayRoot "${WORKING_DIR}/quay-install/" --initUser "${REGISTRY_USER}" --initPassword "${REGISTRY_PASS}" --sslCheckSkip -v

   quay_auths=$(echo -n "${REGISTRY_USER}:${REGISTRY_PASS}" | base64 -w0)
   add_auth_to_pull_secret "${quay_auths}"
   set -x

   popd
}

function create_file_imageset() {

   imageset="$1"

   cat > "${imageset}" << EOF
kind: ImageSetConfiguration
apiVersion: mirror.openshift.io/v2alpha1
mirror:
  platform:
    # graph: true is intentionally omitted. When enabled, oc-mirror generates
    # an updateService.yaml manifest referencing the UpdateService CRD, which
    # does not exist during cluster bootstrap. This causes bootkube to loop
    # indefinitely trying to apply it, eventually timing out and failing the
    # rendezvous node installation. This is particularly an issue when
    # --mirror-path is used with the appliance build, since the updateService.yaml
    # generated here gets picked up via mirrorPath and embedded in the appliance ISO.
    release: $OPENSHIFT_RELEASE_IMAGE
  additionalImages:
  - name: registry.redhat.io/ubi8/ubi:latest
  # Required by the OVE ISO appliance config (additionalImages) so it is available
  # in the local mirror when building the appliance ISO with --mirror-path.
  - name: registry.redhat.io/rhel9/support-tools:latest
EOF

   if [[ "${AGENT_E2E_TEST_BOOT_MODE}" == "ISO_NO_REGISTRY" ]]; then
      append_ove_operators "${imageset}"
   fi

}

# Appends the operators section from the agent-iso-builder appliance-config.yaml
# to the imageset so operator images are included in the mirror and available
# to the appliance builder via --mirror-path.
function append_ove_operators() {

   local imageset=$1
   local full_version
   full_version=$(skopeo inspect --authfile "${PULL_SECRET_FILE}" docker://${OPENSHIFT_RELEASE_IMAGE} \
       | jq -r '.Labels["io.openshift.release"]')
   local major_minor
   major_minor=$(echo "${full_version}" | cut -d'.' -f1,2)
   local iso_builder_image="registry.ci.openshift.org/ocp/${major_minor}:agent-iso-builder"

   echo "Appending OVE operators from ${iso_builder_image} config/${major_minor}/appliance-config.yaml"

   # The agent-iso-builder image is a minimal image with no shell or python3,
   # so use podman cp to extract the file and parse it on the host.
   local tmpdir
   tmpdir=$(mktemp -d)
   _tmpfiles="$_tmpfiles $tmpdir"

   local cid
   cid=$(podman create --authfile "${PULL_SECRET_FILE}" "${iso_builder_image}")
   if ! podman cp "${cid}:/src/config/${major_minor}/appliance-config.yaml" "${tmpdir}/"; then
      podman rm "${cid}" > /dev/null
      return 1
   fi
   podman rm "${cid}" > /dev/null

   local operators_yaml
   operators_yaml=$(python3 -c "
import yaml
with open('${tmpdir}/appliance-config.yaml') as f:
    config = yaml.safe_load(f)
operators = config.get('operators')
if operators:
    print(yaml.dump(operators, default_flow_style=False))
")

   if [[ -n "${operators_yaml}" ]]; then
      echo "  operators:" >> "${imageset}"
      echo "${operators_yaml}" | sed 's/^/  /' >> "${imageset}"
   else
      echo "No operators found in appliance-config.yaml for version ${major_minor}"
   fi

}

# Use the oc-mirror command to generate a tar file of the release image
function mirror_to_file() {

   config="${1}"

   pushd "${WORKING_DIR}"
   oc-mirror --v2 -c "${config}" --authfile "${PULL_SECRET_FILE}" "file://${WORKING_DIR}" --ignore-release-signature --remove-signatures
   popd
}

function publish_image() {

   config=${1}

   pushd "${WORKING_DIR}"
   oc-mirror --v2 --config "${config}" --authfile "${PULL_SECRET_FILE}" --from "file://${WORKING_DIR}" "docker://${LOCAL_REGISTRY_DNS_NAME}:${LOCAL_REGISTRY_PORT}" --ignore-release-signature --remove-signatures
   popd

}

# Set up a mirror using the 'oc mirror' command
# The backend registry can be either 'podman' or 'quay'
function setup_oc_mirror() {

   update_docker_config

   tmpimageset=$(mktemp --tmpdir "imageset--XXXXXXXXXX")
   _tmpfiles="$_tmpfiles $tmpimageset"

   create_file_imageset "$tmpimageset"

   mirror_to_file "$tmpimageset"

   publish_image "$tmpimageset"

   # remove interim file
   rm "${WORKING_DIR}"/mirror_*.tar
}

# Print the release payload images listed in OPENSHIFT_ADDITIONAL_RELEASE_IMAGES,
# one per line, skipping duplicates and OPENSHIFT_RELEASE_IMAGE itself. Every
# entry is validated here, before anything is mirrored. Diagnostics are written
# to stderr so that the output can be read as a list.
function additional_release_images {
   local image
   local seen=" "
   local -a images=()

   read -ra images <<< "${OPENSHIFT_ADDITIONAL_RELEASE_IMAGES//$'\n'/ }"
   for image in "${images[@]}"; do
      validate_additional_release_image "${image}" || return 1
      if [[ "${seen}" == *" ${image} "* ]]; then
         echo "Skipping duplicate OPENSHIFT_ADDITIONAL_RELEASE_IMAGES entry ${image}" >&2
         continue
      fi
      seen="${seen}${image} "
      if [[ "${image}" == "${OPENSHIFT_RELEASE_IMAGE}" ]]; then
         echo "Skipping ${image}: it is OPENSHIFT_RELEASE_IMAGE, which is always mirrored" >&2
         continue
      fi
      echo "${image}"
   done
}

# Fail if a release payload reference is not a plausible image reference that
# can be resolved without ambiguity, i.e. it carries a non-empty tag or a sha256
# digest.
function validate_additional_release_image {
   local image="${1}"

   if [[ ! "${image}" =~ ^[A-Za-z0-9._:@/-]+$ ]] || [[ "${image}" == *".."* ]]; then
      error "Invalid OPENSHIFT_ADDITIONAL_RELEASE_IMAGES entry: ${image}"
      return 1
   fi
   if [[ "${image}" == *"@"* ]]; then
      if [[ "${image//[^@]/}" != "@" ]] || [[ ! "${image}" =~ @sha256:[a-f0-9]{64}$ ]]; then
         error "OPENSHIFT_ADDITIONAL_RELEASE_IMAGES entry ${image} must end in a single sha256 digest"
         return 1
      fi
      return 0
   fi
   if [[ "${image##*/}" != *":"* ]] || [[ "${image##*:}" == "" ]]; then
      error "OPENSHIFT_ADDITIONAL_RELEASE_IMAGES entry ${image} must be referenced by tag or digest"
      return 1
   fi
}

# Write an ImageSetConfiguration that mirrors a single additional release
# payload. Deliberately minimal: no channels, no graph (a generated
# updateService.yaml breaks bootstrap, see create_file_imageset) and no
# platforms, because oc-mirror's default is to mirror the whole payload
# including the multi arch manifest list, byte for byte.
function create_additional_release_imageset {
   local imageset="${1}"
   local release="${2}"

   cat > "${imageset}" << EOF
kind: ImageSetConfiguration
apiVersion: mirror.openshift.io/v2alpha1
mirror:
  platform:
    release: ${release}
EOF
}

# Copy the IDMS and ITMS generated by an oc-mirror workspace into a cluster
# manifests directory. oc-mirror names the generated objects idms-release-0 and
# itms-release-0 in every workspace, so the payload prefix is prepended to
# metadata.name to keep the objects unique. That rename is the only modification
# made to the output of the tool.
function install_additional_release_mirror_sets {
   local cluster_resources_dir="${1}"
   local manifests_dir="${2}"
   local prefix="${3}"
   local release="${4}"
   local kind source target
   local found=0

   for kind in idms itms; do
      source="${cluster_resources_dir}/${kind}-oc-mirror.yaml"
      if [[ ! -f "${source}" ]]; then
         continue
      fi
      found=1
      target="${manifests_dir}/${prefix}-${kind}.yaml"
      # This function runs in an "if !" context at its call site, so errexit is
      # not in effect here: check the write explicitly
      if ! sed -e "s/^  name: /  name: ${prefix}-/" "${source}" > "${target}"; then
         error "Failed to write ${target} for additional release payload ${release}"
         return 1
      fi
   done

   if [[ "${found}" -eq 0 ]]; then
      error "oc-mirror generated no IDMS or ITMS for additional release payload ${release}"
      return 1
   fi
}

# Remove the mirror set manifests owned by this feature from a cluster manifests
# directory. Without a keep list every such file is removed, which is what an
# empty configuration asks for. With a keep list (the file names that the current
# run installed) everything else is removed, so a shortened list or a payload
# that stopped producing one of the two kinds does not leave rules behind.
function remove_additional_release_manifests {
   local manifests_dir="${1}"
   shift
   local target name keep
   local -a keep_names=("$@")

   if [[ ! -d "${manifests_dir}" ]]; then
      return 0
   fi
   for target in "${manifests_dir}"/additional-release-[0-9]*-*.yaml; do
      [[ -e "${target}" ]] || continue
      name="${target##*/}"
      for keep in "${keep_names[@]}"; do
         if [[ "${name}" == "${keep}" ]]; then
            continue 2
         fi
      done
      if ! rm -f "${target}"; then
         error "Failed to remove stale mirror set ${target}"
         return 1
      fi
   done
}

# Mirror every payload in OPENSHIFT_ADDITIONAL_RELEASE_IMAGES into the local
# registry with oc-mirror, one invocation per payload, and install the generated
# mirror sets into manifests_dir. This is independent of MIRROR_COMMAND: the
# installation payload keeps using whatever MIRROR_COMMAND selects.
#
# Mirroring disabled is not an error: the list is simply unused. This is the
# single place that reports that, so the warning is emitted once per run however
# many steps source validation.sh.
function mirror_additional_release_images {
   local manifests_dir="${1}"
   local listing image workspace imageset attempt prefix
   local index=0
   local rc=0
   local staging workspace_suffix
   local -a images=()

   if ! listing=$(additional_release_images); then
      return 1
   fi
   if [[ -z "${listing}" ]]; then
      # Nothing is configured, so withdraw any rules left by an earlier run
      if ! remove_additional_release_manifests "${manifests_dir}"; then
         return 1
      fi
      return 0
   fi
   mapfile -t images <<< "${listing}"

   if ! is_mirroring; then
      # The payloads cannot be mirrored, so the list is ignored. Warn rather
      # than fail, and withdraw any rules an earlier mirroring run installed so
      # that the cluster is not pointed at payloads which were never mirrored.
      echo "WARNING: OPENSHIFT_ADDITIONAL_RELEASE_IMAGES is set but image mirroring is not enabled" >&2
      echo "WARNING: These payloads will NOT be mirrored; set MIRROR_IMAGES=true to mirror them" >&2
      if ! remove_additional_release_manifests "${manifests_dir}"; then
         return 1
      fi
      return 0
   fi

   if ! command -v oc-mirror > /dev/null 2>&1; then
      error "oc-mirror is required for OPENSHIFT_ADDITIONAL_RELEASE_IMAGES but is not installed"
      error "Run 01_install_requirements.sh (IPI) or agent/01_agent_requirements.sh (agent)"
      return 1
   fi

   # Stage the credentials where oc-mirror reads them. setup_oc_mirror stages the
   # same file, and a second staging would replace the saved copy of the original
   # auth file, so skip it when it has already happened. This function may be
   # called in a context where errexit is not in effect, so check the result.
   if [[ -z "${oc_mirror_credentials_staged:-}" ]]; then
      if ! update_docker_config; then
         error "Failed to stage registry credentials for oc-mirror"
         return 1
      fi
   fi

   # Stage the generated mirror sets next to the manifests directory, on the same
   # filesystem, so that installing them is a rename rather than a cross-device
   # copy. They are installed only after every payload has been mirrored.
   if ! mkdir -p "$(dirname "${manifests_dir}")"; then
      error "Failed to create $(dirname "${manifests_dir}")"
      return 1
   fi
   # Drop staging directories left behind by an interrupted run
   rm -rf "$(dirname "${manifests_dir}")"/.additional-release-staging--*
   if ! staging=$(mktemp -d "$(dirname "${manifests_dir}")/.additional-release-staging--XXXXXXXXXX"); then
      error "Failed to create a staging directory for the additional release mirror sets"
      return 1
   fi
   _tmpfiles="${_tmpfiles} ${staging}"

   for image in "${images[@]}"; do
      index=$((index + 1))
      prefix=$(printf 'additional-release-%02d' "${index}")
      # One workspace per payload: oc-mirror keeps its state there, and deriving
      # the name from the reference keeps the payloads independent
      if ! workspace_suffix=$(printf '%s' "${image}" | sha256sum | cut -c1-12); then
         error "Failed to derive a workspace name for ${image}"
         rc=1
         break
      fi
      workspace="${WORKING_DIR}/oc-mirror-additional/${workspace_suffix}"

      if ! imageset=$(mktemp --tmpdir "additional-release-imageset--XXXXXXXXXX"); then
         error "Failed to create an ImageSetConfiguration for ${image}"
         rc=1
         break
      fi
      _tmpfiles="${_tmpfiles} ${imageset}"
      if ! create_additional_release_imageset "${imageset}" "${image}"; then
         error "Failed to write the ImageSetConfiguration for ${image}"
         rc=1
         break
      fi

      # Always mirror, even when an earlier run already mirrored this payload.
      # oc-mirror checks the destination itself and copies only what is missing,
      # so a repeat costs metadata round trips; a cache of our own would risk
      # reporting success for content the registry no longer has.
      echo "Mirroring additional release payload ${image} into ${LOCAL_REGISTRY_DNS_NAME}:${LOCAL_REGISTRY_PORT}"
      for attempt in 1 2 3; do
         if oc-mirror --v2 --config "${imageset}" --authfile "${PULL_SECRET_FILE}" \
               --workspace "file://${workspace}" \
               "docker://${LOCAL_REGISTRY_DNS_NAME}:${LOCAL_REGISTRY_PORT}" \
               --ignore-release-signature --remove-signatures; then
            break
         fi
         if [[ "${attempt}" -eq 3 ]]; then
            error "Failed to mirror additional release payload ${image} after ${attempt} attempts"
            rc=1
            break
         fi
         echo "Mirroring ${image} failed, retrying in 60 seconds..."
         sleep 60
      done
      if [[ "${rc}" -ne 0 ]]; then
         break
      fi

      if ! install_additional_release_mirror_sets \
            "${workspace}/working-dir/cluster-resources" \
            "${staging}" \
            "${prefix}" \
            "${image}"; then
         rc=1
         break
      fi
   done

   if [[ "${rc}" -ne 0 ]]; then
      rm -rf "${staging}"
      return 1
   fi

   if ! mkdir -p "${manifests_dir}"; then
      error "Failed to create ${manifests_dir}"
      rm -rf "${staging}"
      return 1
   fi
   # Rename the new files into place, then drop whatever the current run did not
   # install. A failure part way through leaves a mixture of the old and the new
   # sets rather than an empty directory, and fails the run.
   local -a installed=()
   for target in "${staging}"/additional-release-*.yaml; do
      [[ -e "${target}" ]] || continue
      if ! mv -f "${target}" "${manifests_dir}/"; then
         error "Failed to install ${target##*/} in ${manifests_dir}"
         rc=1
         break
      fi
      installed+=("${target##*/}")
   done
   if [[ "${rc}" -eq 0 && "${#installed[@]}" -eq 0 ]]; then
      error "No mirror sets were installed for the configured additional release payloads"
      rc=1
   fi
   if [[ "${rc}" -eq 0 ]]; then
      if ! remove_additional_release_manifests "${manifests_dir}" "${installed[@]}"; then
         rc=1
      fi
   fi
   rm -rf "${staging}"
   return "${rc}"
}
