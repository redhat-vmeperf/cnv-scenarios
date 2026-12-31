#!/bin/bash
#
# Direct-Snapshot-Density Validation Script
# Percentage-based SSH sampling (same pattern as per-host-density).
# CNV-104705: golden DV -> VolumeSnapshot -> PVC dataSource (no CDI) -> VM.
#

set -eo pipefail

VALIDATION_LOG=""

function log_validation_start() {
    local function_name="$1"
    local timestamp
    timestamp=$(date -Iseconds)
    echo "[${timestamp}] ======== VALIDATION START: ${function_name} ========" | tee -a "${VALIDATION_LOG:-/dev/null}"
}

function log_validation_checkpoint() {
    local phase="$1"
    local status="$2"
    local message="$3"
    local timestamp
    timestamp=$(date -Iseconds)
    echo "[${timestamp}] [${phase}] ${status}: ${message}" | tee -a "${VALIDATION_LOG:-/dev/null}"
}

function log_validation_end() {
    local status="$1"
    local duration="$2"
    local timestamp
    timestamp=$(date -Iseconds)
    echo "[${timestamp}] ======== VALIDATION END: ${status} (Duration: ${duration}) ========" | tee -a "${VALIDATION_LOG:-/dev/null}"
}

function save_validation_report() {
    local test_name="$1"
    local status="$2"
    local namespace="$3"
    local params_json="$4"
    local validations_json="$5"
    local results_dir="$6"
    local report_file="${results_dir}/validation-${test_name}.json"
    local timestamp
    timestamp=$(date -Iseconds)

    cat >"${report_file}" <<EOF
{
    "test_name": "${test_name}",
    "status": "${status}",
    "timestamp": "${timestamp}",
    "namespace": "${namespace}",
    "params": ${params_json},
    "validations": ${validations_json}
}
EOF
    echo "Validation report saved to: ${report_file}"
}

# Capture help first: grep -q under pipefail can SIGPIPE virtctl (exit 141).
ssh_help=$(virtctl ssh --help 2>&1 || true)
if grep -q -- "--local-ssh " <<<"${ssh_help}"; then
    LOCAL_SSH="--local-ssh"
else
    LOCAL_SSH=""
fi

# Probe one VM over virtctl ssh with retries. Returns 0 on SSH_OK.
function ssh_probe_vm() {
    local vm_ns="$1"
    local vm="$2"
    local private_key="$3"
    local vm_user="$4"
    local guest_os="$5"
    local max_ssh_retries="$6"
    local retry_count=0
    local last_error=""
    local ssh_cmd="hostname && echo SSH_OK"

    if [ "${guest_os}" = "windows" ]; then
        ssh_cmd='powershell.exe -NoProfile -Command "$env:COMPUTERNAME; echo SSH_OK"'
    fi

    while [ ${retry_count} -lt "${max_ssh_retries}" ]; do
        local ssh_test
        # shellcheck disable=SC2086
        ssh_test=$(virtctl ssh ${LOCAL_SSH} \
            --local-ssh-opts="-o StrictHostKeyChecking=no" \
            --local-ssh-opts="-o UserKnownHostsFile=/dev/null" \
            --local-ssh-opts="-o ConnectTimeout=15" \
            --local-ssh-opts="-o BatchMode=yes" \
            --local-ssh-opts="-o PasswordAuthentication=no" \
            --local-ssh-opts="-o PreferredAuthentications=publickey" \
            -n "${vm_ns}" -i "${private_key}" \
            --command "${ssh_cmd}" \
            "${vm_user}@vmi/${vm}" 2>&1 || echo "SSH_FAILED")

        if [[ "${ssh_test}" == *SSH_OK* ]]; then
            if [ ${retry_count} -gt 0 ]; then
                echo "PASS (after ${retry_count} retries)"
            else
                echo "PASS"
            fi
            return 0
        fi

        last_error="${ssh_test%%$'\n'*}"
        retry_count=$((retry_count + 1))
        if [ ${retry_count} -lt "${max_ssh_retries}" ]; then
            echo -n "retry ${retry_count}/${max_ssh_retries}... "
            sleep 15
        fi
    done

    echo "FAIL (after ${max_ssh_retries} retries)"
    echo "    Last error: ${last_error}"
    return 1
}

# Sample N% of VMs and SSH-validate. Sets ssh_* and may set overall_status=FAILURE.
function run_ssh_sample() {
    local ns_flag="$1"
    local label_selector="$2"
    local total_vms="$3"
    local percentage_to_validate="$4"
    local private_key="$5"
    local vm_user="$6"
    local guest_os="$7"
    local max_ssh_retries="$8"

    local ssh_validation_start
    ssh_validation_start=$(date +%s)

    local vms_to_validate=$((total_vms * percentage_to_validate / 100))
    [ "${vms_to_validate}" -lt 1 ] && vms_to_validate=1

    echo ""
    echo "=============================================="
    echo "  SSH Validation Phase"
    echo "=============================================="
    echo "Total VMs:        ${total_vms}"
    echo "Validation %:     ${percentage_to_validate}%"
    echo "VMs to validate:  ${vms_to_validate}"
    echo ""

    local all_vms selected_vms
    # shellcheck disable=SC2086
    all_vms=$(oc get vm ${ns_flag} -l "${label_selector}" -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{end}')
    selected_vms=$(echo "${all_vms}" | tr ' ' '\n' | grep -v '^$' | shuf -n "${vms_to_validate}")

    echo "Randomly selected VMs for SSH validation:"
    echo "${selected_vms}" | sed -n '1,5p'
    [ "${vms_to_validate}" -gt 5 ] && echo "... and $((vms_to_validate - 5)) more"
    echo ""

    ssh_vms_validated=0
    ssh_vms_passed=0
    ssh_vms_failed=0
    local vm_num=0
    for vm_entry in ${selected_vms}; do
        vm_num=$((vm_num + 1))
        local vm_ns vm
        vm_ns=$(echo "${vm_entry}" | cut -d'/' -f1)
        vm=$(echo "${vm_entry}" | cut -d'/' -f2)
        echo -n "[${vm_num}/${vms_to_validate}] Testing ${vm} (ns: ${vm_ns})... "
        ssh_vms_validated=$((ssh_vms_validated + 1))
        if ssh_probe_vm "${vm_ns}" "${vm}" "${private_key}" "${vm_user}" "${guest_os}" "${max_ssh_retries}"; then
            ssh_vms_passed=$((ssh_vms_passed + 1))
        else
            ssh_vms_failed=$((ssh_vms_failed + 1))
        fi
    done

    ssh_validation_duration=$(($(date +%s) - ssh_validation_start))

    echo ""
    echo "=============================================="
    echo "  SSH Validation Summary"
    echo "=============================================="
    echo "VMs Validated: ${ssh_vms_validated}"
    echo "Passed:        ${ssh_vms_passed}"
    echo "Failed:        ${ssh_vms_failed}"
    echo "Duration:      ${ssh_validation_duration}s"
    echo "=============================================="

    if [ "${ssh_vms_failed}" -eq 0 ]; then
        ssh_validation_status="PASS"
        log_validation_checkpoint "ssh_validation" "PASS" "${ssh_vms_passed}/${ssh_vms_validated} VMs SSH accessible"
    else
        ssh_validation_status="FAIL"
        log_validation_checkpoint "ssh_validation" "FAIL" "${ssh_vms_passed}/${ssh_vms_validated} VMs SSH accessible, ${ssh_vms_failed} failed"
        overall_status="FAILURE"
    fi
}

function write_vm_running_report() {
    local namespace="$1"
    local label_key="$2"
    local label_value="$3"
    local total_vms="$4"
    local running_vms="$5"
    local node_count="$6"
    local phase_duration="$7"
    local running_check_duration="$8"
    local private_key="$9"
    local percentage_to_validate="${10}"
    local max_ssh_retries="${11}"
    local results_dir="${12}"
    local running_status="${13}"

    local params_json validations_json
    params_json=$(
        cat <<PARAMS
{
    "label_key": "${label_key}",
    "label_value": "${label_value}",
    "total_vms": ${total_vms},
    "running_vms": ${running_vms},
    "nodes_used": ${node_count},
    "phase_duration_seconds": ${phase_duration},
    "running_check_duration_seconds": ${running_check_duration},
    "ssh_validation": {
        "enabled": $([ -n "${private_key}" ] && echo "true" || echo "false"),
        "percentage_configured": ${percentage_to_validate},
        "max_retries_configured": ${max_ssh_retries},
        "retry_interval_seconds": 15,
        "vms_validated": ${ssh_vms_validated},
        "vms_passed": ${ssh_vms_passed},
        "vms_failed": ${ssh_vms_failed},
        "duration_seconds": ${ssh_validation_duration}
    }
}
PARAMS
    )
    validations_json=$(
        cat <<VALIDATIONS
[
    {"phase": "vm_discovery", "status": "PASS", "message": "Found ${total_vms} VMs", "duration_seconds": 0},
    {"phase": "vm_running_state", "status": "${running_status}", "message": "${running_vms}/${total_vms} VMs running", "duration_seconds": ${running_check_duration}},
    {"phase": "ssh_validation", "status": "${ssh_validation_status}", "message": "${ssh_vms_passed}/${ssh_vms_validated} VMs SSH accessible", "duration_seconds": ${ssh_validation_duration}}
]
VALIDATIONS
    )
    save_validation_report "vm-running" "${overall_status}" "${namespace}" "${params_json}" "${validations_json}" "${results_dir}"
}

function check_vm_running() {
    local label_key="$1"
    local label_value="$2"
    local namespace="$3"
    local private_key="${4:-}"
    local vm_user="${5:-}"
    local percentage_to_validate="${6:-25}"
    local max_ssh_retries="${7:-8}"
    local results_dir="${8:-/tmp/kube-burner-validations}"
    local guest_os="${9:-linux}"
    local run_uuid="${10:-}"

    local label_selector="${label_key}=${label_value}"
    [ -n "${run_uuid}" ] && label_selector="${label_selector},kube-burner.io/uuid=${run_uuid}"

    mkdir -p "${results_dir}"
    VALIDATION_LOG="${results_dir}/validation.log"

    local ns_flag="-n ${namespace}"
    [ "${namespace}" = "all" ] && ns_flag="-A"

    echo "=============================================="
    echo "  check_vm_running Validation"
    echo "=============================================="
    echo "Namespace:         ${namespace}"
    echo "Label:             ${label_key}=${label_value}"
    echo "Run UUID:          ${run_uuid:-all runs}"
    echo "SSH User:          ${vm_user:-not provided}"
    echo "Guest OS:          ${guest_os}"
    echo "SSH Validation:    ${percentage_to_validate}%"
    echo "SSH Max Retries:   ${max_ssh_retries} (15s interval)"
    echo "Results Dir:       ${results_dir}"
    echo ""

    log_validation_start "check_vm_running"
    local phase_start_time
    phase_start_time=$(date +%s)

    local total_vms
    # shellcheck disable=SC2086
    total_vms=$(oc get vm ${ns_flag} -l "${label_selector}" --no-headers 2>/dev/null | wc -l)
    if [ "${total_vms}" -eq 0 ]; then
        echo "ERROR: No VMs found with label ${label_key}=${label_value}"
        log_validation_checkpoint "vm_discovery" "FAIL" "No VMs found"
        local phase_duration=$(($(date +%s) - phase_start_time))
        log_validation_end "FAILURE" "${phase_duration}s"
        save_validation_report "vm-running" "FAILURE" "${namespace}" \
            "{\"phase_duration_seconds\": ${phase_duration}, \"total_vms\": 0}" \
            '[{"phase": "vm_discovery", "status": "FAIL", "message": "No VMs found", "duration_seconds": 0}]' \
            "${results_dir}"
        return 1
    fi
    log_validation_checkpoint "vm_discovery" "PASS" "Found ${total_vms} VMs"
    echo "Total VMs found: ${total_vms}"

    local running_check_start running_vms running_check_duration
    running_check_start=$(date +%s)
    # shellcheck disable=SC2086
    running_vms=$(oc get vm ${ns_flag} -l "${label_selector}" -o jsonpath='{.items[?(@.status.ready==true)].metadata.name}' | wc -w)
    running_check_duration=$(($(date +%s) - running_check_start))
    echo "Running VMs: ${running_vms}/${total_vms}"

    local node_distribution
    # shellcheck disable=SC2086
    node_distribution=$(oc get vmi ${ns_flag} -l "${label_selector}" \
        -o jsonpath='{range .items[*]}{.status.nodeName}{"\n"}{end}' 2>/dev/null |
        sort | uniq -c | sort -rn || echo "  Unable to get node distribution")
    echo ""
    echo "VM Distribution by Node:"
    if [ -n "${node_distribution}" ]; then
        echo "${node_distribution}" | while read -r count node; do
            echo "  ${node}: ${count} VMs"
        done
    fi
    echo ""

    overall_status="SUCCESS"
    local running_status="PASS"
    ssh_validation_status="SKIP"
    ssh_vms_validated=0
    ssh_vms_passed=0
    ssh_vms_failed=0
    ssh_validation_duration=0

    if [ "${running_vms}" -ne "${total_vms}" ]; then
        echo "ERROR: Not all VMs are running. Expected: ${total_vms}, Running: ${running_vms}"
        log_validation_checkpoint "vm_running_state" "FAIL" "Expected ${total_vms} running, got ${running_vms}"
        overall_status="FAILURE"
        running_status="FAIL"
    else
        log_validation_checkpoint "vm_running_state" "PASS" "All ${total_vms} VMs are running"
        echo "SUCCESS: All VMs are running"
        if [ -n "${private_key}" ] && [ -n "${vm_user}" ] && [ "${percentage_to_validate}" -gt 0 ]; then
            run_ssh_sample "${ns_flag}" "${label_selector}" "${total_vms}" \
                "${percentage_to_validate}" "${private_key}" "${vm_user}" "${guest_os}" "${max_ssh_retries}"
        elif [ -z "${private_key}" ] || [ -z "${vm_user}" ]; then
            log_validation_checkpoint "ssh_validation" "SKIP" "SSH credentials not provided"
            echo "SSH validation: SKIPPED (credentials not provided)"
        else
            log_validation_checkpoint "ssh_validation" "SKIP" "SSH validation disabled (percentage=0)"
            echo "SSH validation: SKIPPED (disabled)"
        fi
    fi

    local phase_duration node_count
    phase_duration=$(($(date +%s) - phase_start_time))
    log_validation_end "${overall_status}" "${phase_duration}s"
    # Tolerate oc failure without a second || echo that doubles the count under pipefail.
    # shellcheck disable=SC2086
    node_count=$({ oc get vmi ${ns_flag} -l "${label_selector}" \
        -o jsonpath='{range .items[*]}{.status.nodeName}{"\n"}{end}' 2>/dev/null || true; } |
        sed '/^$/d' | sort -u | wc -l)

    write_vm_running_report "${namespace}" "${label_key}" "${label_value}" \
        "${total_vms}" "${running_vms}" "${node_count}" "${phase_duration}" \
        "${running_check_duration}" "${private_key}" "${percentage_to_validate}" \
        "${max_ssh_retries}" "${results_dir}" "${running_status}"

    [ "${overall_status}" = "FAILURE" ] && return 1
    return 0
}

case "$1" in
    check_vm_running)
        shift
        check_vm_running "$@"
        ;;
    *)
        echo "Usage: $0 check_vm_running [args...]"
        echo ""
        echo "check_vm_running <label_key> <label_value> <namespace> [private_key] [vm_user] [percentage_to_validate] [max_ssh_retries] [results_dir] [guest_os] [run_uuid]"
        exit 1
        ;;
esac
