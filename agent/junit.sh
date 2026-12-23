
#!/usr/bin/env bash

# Generate synthetic JUnit test results for ABI Component Readiness
# monitoring in Sippy. The report is stored in ${LOGDIR}/junit_abi.xml
# and collected by the existing CI artifact collection mechanism.
#
# Reporting model
# ---------------
# Each phase follows a fail-by-default approach: its test is initially
# marked as failed and updated to passed upon successful completion.
# This handles unexpected interruptions (including SIGKILL and timeouts)
# without relying on exit traps, provided the artifact is collected.
#
# Expected events and corresponding test results:
#
# +------------------------+-------+--------------+
# | Event                  | Setup | Installation |
# +------------------------+-------+--------------+
# | setup_started          | FAIL  | Not reported |
# | setup_completed        | PASS  | Not reported |
# | installation_started   | PASS  | FAIL         |
# | installation_completed | PASS  | PASS         |
# | installation_skipped   | PASS  | SKIPPED      |
# +------------------------+-------+--------------+
#
# Stateless design
# ----------------
# Each event represents a complete snapshot of the workflow state.
# The report is regenerated from the event and current configuration,
# without reading previous results or maintaining shared runtime state.
#
# This makes the helper idempotent and allows independent scripts to
# report events. The caller is responsible for their correct ordering;
# no transition validation is performed.
#
# The report is replaced atomically to preserve the last recorded state
# in case of interruption.
#
# Synthetic tests and ownership
# -----------------------------
# All tests belong to the ABI component through ci-test-mapping.
# Feature tags identify the corresponding capabilities.
#
# +--------------+-----------------+--------------------------+
# | Test         | Boot mode       | Capabilities             |
# +--------------+-----------------+--------------------------+
# | Setup        | Any             | AgentBasedInstallation   |
# | Installation | Standard        | AgentBasedInstallation   |
# | Installation | ISO_NO_REGISTRY | AgentBasedInstallation   |
# |              |                 | NoRegistryClusterInstall |
# +--------------+-----------------+--------------------------+
#
# Full test names:
#
#   [Feature:AgentBasedInstallation] ABI setup completes successfully
#   [Feature:AgentBasedInstallation] ABI installation completes successfully
#   [Feature:AgentBasedInstallation] [Feature:NoRegistryClusterInstall] ABI installation completes successfully
#
# At most two test cases are reported per execution: the common setup
# test and the installation test corresponding to the selected boot mode.
#
# Test names must remain stable across releases to preserve historical
# comparisons. Job-specific attributes (topology, network stack, platform,
# etc.) are intentionally omitted, as they are handled by Sippy Variants.

# Best-effort reporting: failures must not interrupt the ABI workflow.
function report_abi_status() {
    if ! generate_abi_junit "$@"; then
        echo "WARNING: Failed to update ABI JUnit report ($1)" >&2
    fi

    return 0
}

function generate_abi_junit() {
    local event="${1}"
    local feature_tags="[Feature:AgentBasedInstallation]"
    local setup_result=""
    local install_result=""
    local tests=2
    local failures=0
    local skipped=0

    case "${event}" in
        setup_started)
            tests=1
            failures=1
            setup_result='<failure message="Setup not completed"/>'
            ;;
        setup_completed)
            tests=1
            ;;
        installation_started)
            failures=1
            install_result='<failure message="Installation not completed"/>'
            ;;
        installation_completed)
            ;;
        installation_skipped)
            skipped=1
            install_result='<skipped message="Install completion not requested"/>'
            ;;
        *)
            echo "Invalid ABI event: ${event}" >&2
            return 1
            ;;
    esac

    # No-registry installation is a specific ABI capability.
    if [[ "${AGENT_E2E_TEST_BOOT_MODE:-ISO}" == "ISO_NO_REGISTRY" ]]; then
        feature_tags+=" [Feature:NoRegistryClusterInstall]"
    fi

    if [[ -z "${LOGDIR:-}" ]]; then
        echo "LOGDIR is not defined" >&2
        return 1
    fi

    mkdir -p "${LOGDIR}" || return 1

    local junit_file="${LOGDIR}/junit_abi.xml"
    local tmp_file

    # Create the temporary file in the same directory to ensure
    # that the final rename is atomic.
    tmp_file=$(mktemp "${LOGDIR}/.abi-junit.XXXXXX") || return 1

    # Generate the complete report for the current event.
    if ! {
        echo '<?xml version="1.0" encoding="UTF-8"?>'
        echo "<testsuite name=\"ABI\" tests=\"${tests}\" failures=\"${failures}\" errors=\"0\" skipped=\"${skipped}\">"

        echo '  <testcase name="[Feature:AgentBasedInstallation] ABI setup completes successfully">'
        echo "    ${setup_result}"
        echo '  </testcase>'

        if [[ "${tests}" == 2 ]]; then
            echo "  <testcase name=\"${feature_tags} ABI installation completes successfully\">"
            echo "    ${install_result}"
            echo '  </testcase>'
        fi

        echo '</testsuite>'
    } > "${tmp_file}"; then
        rm -f "${tmp_file}"
        return 1
    fi

    # Replace the previous report only after the new one has been
    # completely generated.
    if ! mv -f "${tmp_file}" "${junit_file}"; then
        rm -f "${tmp_file}"
        return 1
    fi
}
