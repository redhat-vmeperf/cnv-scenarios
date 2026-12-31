#!/bin/bash
# requested-ip-udn validation.
# kube-burner feeds this file to `/bin/sh -s` (shebang ignored) with cwd set
# to the scenario directory. On RHEL and Fedora, /bin/sh is bash, so this
# file runs as bash. Sibling scale scripts use the same path and do not need
# a separate /bin/sh shim. Source helpers by scenario-relative path because
# BASH_SOURCE is empty under `sh -s`.

set -euo pipefail

load_helpers() {
    local candidate
    for candidate in \
        "config/scripts/lib.sh" \
        "$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" && pwd)/lib.sh"; do
        if [[ -f "${candidate}" ]]; then
            # shellcheck disable=SC1090,SC1091
            source "${candidate}"
            local phase_file
            phase_file="$(dirname "${candidate}")/phases.sh"
            if [[ "${candidate}" == "config/scripts/lib.sh" ]]; then
                phase_file="config/scripts/phases.sh"
            fi
            # shellcheck disable=SC1090,SC1091
            source "${phase_file}"
            return 0
        fi
    done
    echo "ERROR: lib.sh not found; run from the scenario directory" >&2
    exit 2
}

load_helpers

MAX_RETRIES=130
MAX_SHORT_WAITS=12
SHORT_WAIT=5
LONG_WAIT=30

read_cfg() {
    local -n _cfg_ref="$1"
    shift
    local arg
    for arg in "$@"; do
        [[ "${arg}" == *"="* ]] && _cfg_ref["${arg%%=*}"]="${arg#*=}"
    done
}

annotation_ip() {
    local raw="$1"
    local udn_name="$2"
    jq -r --arg udn "${udn_name}" \
        '.spec.template.metadata.annotations["network.kubevirt.io/addresses"]
         | fromjson? | .[$udn]
         | if type == "array" then .[0] else . end // empty' <<<"${raw}" 2>/dev/null || true
}

vmi_ip() {
    local raw="$1"
    local udn_name="$2"
    jq -r --arg udn "${udn_name}" \
        '([.status.interfaces[]? | select(.name == $udn) | .ipAddress][0]
          // [.status.interfaces[]?.ipAddress][0] // empty)' <<<"${raw}" 2>/dev/null || true
}

params_json() {
    jq -cn \
        --arg namespace "$1" \
        --arg labelKey "$2" \
        --arg labelValue "$3" \
        --arg udnName "$4" \
        --arg vmCount "$5" \
        --arg ipOffset "$6" \
        --arg udnSubnet "$7" \
        --arg validateSSH "$8" \
        --arg sshSamplePercent "$9" \
        --arg maxSshRetries "${10}" \
        --arg sshRetryDelaySeconds "${11}" \
        --arg sshValidatorImage "${12}" \
        '{namespace: $namespace, labelKey: $labelKey, labelValue: $labelValue,
          udnName: $udnName, vmCount: $vmCount, ipOffset: $ipOffset,
          udnSubnet: $udnSubnet, validateSSH: $validateSSH,
          sshSamplePercent: $sshSamplePercent, maxSshRetries: $maxSshRetries,
          sshRetryDelaySeconds: $sshRetryDelaySeconds,
          sshValidatorImage: $sshValidatorImage}'
}

emit_config_failure() {
    local results_dir="$1"
    local namespace="$2"
    local message="$3"
    local params="$4"
    local one validations_json

    echo "${message}"
    one=$(make_validation "config_validation" "FAIL" "${message}" '{}')
    validations_json=$(printf '%s\n' "${one}" | jq -s .)
    save_validation_report "requested-ip-udn" "FAILED" "${namespace}" \
        "${params}" "${validations_json}" "${results_dir}"
}

check_requested_ip_udn() {
    local label_key="$1"
    local label_value="$2"
    local namespace="$3"
    local results_dir="$4"
    shift 4
    local -A cfg=()
    read_cfg cfg "$@"

    local udn_name="${cfg[udnName]:-scale-test-udn}"
    local vm_count="${cfg[vmCount]:-10}"
    local ip_offset="${cfg[ipOffset]:-0}"
    local udn_subnet="${cfg[udnSubnet]:-}"
    local validate_ssh="${cfg[validateSSH]:-true}"
    local ssh_sample_percent="${cfg[sshSamplePercent]:-25}"
    local max_ssh_retries="${cfg[maxSshRetries]:-10}"
    local ssh_retry_delay_seconds="${cfg[sshRetryDelaySeconds]:-5}"
    local ssh_validator_image="${cfg[sshValidatorImage]:-image-registry.openshift-image-registry.svc:5000/openshift/network-tools:latest}"
    local vm_password vm_user
    vm_password="$(decode_b64_arg "${cfg[vmPasswordB64]:-}")"
    vm_user="$(decode_b64_arg "${cfg[vmUserB64]:-}")"
    [[ -n "${vm_password}" ]] || vm_password="gocubsgo"
    [[ -n "${vm_user}" ]] || vm_user="cirros"

    mkdir -p "${results_dir}"
    local params
    params=$(params_json "${namespace}" "${label_key}" "${label_value}" \
        "${udn_name}" "${vm_count}" "${ip_offset}" "${udn_subnet}" \
        "${validate_ssh}" "${ssh_sample_percent}" "${max_ssh_retries}" \
        "${ssh_retry_delay_seconds}" "${ssh_validator_image}")
    local config_error=""
    if ! config_error=$(validate_config "${udn_name}" "${vm_count}" "${ip_offset}" \
        "${validate_ssh}" "${ssh_sample_percent}" "${max_ssh_retries}" \
        "${ssh_retry_delay_seconds}" "${udn_subnet}" "${vm_user}" "${ssh_validator_image}"); then
        emit_config_failure "${results_dir}" "${namespace}" "${config_error}" "${params}"
        return 2
    fi
    if ! is_dns_label "${namespace}"; then
        emit_config_failure "${results_dir}" "${namespace}" \
            "ERROR: namespace must be a DNS label" "${params}"
        return 2
    fi
    run_phases_and_report "${namespace}" "${label_key}" "${label_value}" \
        "${udn_name}" "${vm_count}" "${validate_ssh}" "${vm_password}" "${vm_user}" \
        "${ssh_sample_percent}" "${max_ssh_retries}" "${ssh_retry_delay_seconds}" \
        "${ssh_validator_image}" "${params}" "${results_dir}"
}

run_phases_and_report() {
    local namespace="$1"
    local label_key="$2"
    local label_value="$3"
    local udn_name="$4"
    local vm_count="$5"
    local validate_ssh="$6"
    local vm_password="$7"
    local vm_user="$8"
    local ssh_sample_percent="$9"
    local max_ssh_retries="${10}"
    local ssh_retry_delay_seconds="${11}"
    local ssh_validator_image="${12}"
    local params="${13}"
    local results_dir="${14}"
    # Passed by name into phase namerefs.
    # shellcheck disable=SC2034
    local vms="" vm_names="" actual_count=0
    # shellcheck disable=SC2034
    local -a validations=() expected_ips=()
    local overall_status="SUCCESS"
    local start_time=${SECONDS}

    log_validation_start "check_requested_ip_udn"
    phase_vm_discovery "${namespace}" "${label_key}" "${label_value}" "${vm_count}" \
        vms vm_names actual_count validations overall_status
    phase_ip_match "${namespace}" "${udn_name}" "${vm_names}" "${actual_count}" \
        expected_ips validations overall_status
    phase_ipam "${namespace}" "${actual_count}" expected_ips validations overall_status
    phase_guest "${namespace}" "${udn_name}" "${vm_names}" "${actual_count}" \
        "${validate_ssh}" "${vm_password}" "${vm_user}" "${ssh_sample_percent}" \
        "${max_ssh_retries}" "${ssh_retry_delay_seconds}" "${ssh_validator_image}" \
        validations overall_status

    local duration=$((SECONDS - start_time))
    echo
    echo "════════════════════════════════════════════════"
    echo "  check_requested_ip_udn ${overall_status} (${duration}s)"
    echo "════════════════════════════════════════════════"
    log_validation_end "${overall_status}" "${duration}"
    local validations_json
    validations_json=$(printf '%s\n' "${validations[@]}" | jq -s .)
    save_validation_report "requested-ip-udn" "${overall_status}" "${namespace}" \
        "${params}" "${validations_json}" "${results_dir}"
    [[ "${overall_status}" == "SUCCESS" ]]
}

retry_validation() {
    local validation_func="$1"
    shift
    local attempt result wait_time

    for ((attempt = 1; attempt <= MAX_RETRIES; attempt++)); do
        echo
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  Attempt ${attempt}/${MAX_RETRIES}: ${validation_func}"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        if "${validation_func}" "$@"; then
            echo "  ${validation_func} completed successfully on attempt ${attempt}"
            return 0
        else
            result=$?
        fi
        if ((result == 2)); then
            echo "ERROR: permanent configuration error; validation will not be retried"
            return "${result}"
        fi
        if ((attempt == MAX_RETRIES)); then
            echo "  ${validation_func} failed after ${MAX_RETRIES} attempts"
            return 1
        fi
        if ((attempt < MAX_SHORT_WAITS)); then
            wait_time="${SHORT_WAIT}"
        else
            wait_time="${LONG_WAIT}"
        fi
        echo "  Waiting ${wait_time}s before retry"
        sleep "${wait_time}"
    done
}

main() {
    case "${1:-}" in
        check_requested_ip_udn)
            shift
            retry_validation check_requested_ip_udn "$@"
            ;;
        *)
            echo "Usage: $0 check_requested_ip_udn <label_key> <label_value> <namespace> <results_dir> [key=value ...]"
            return 2
            ;;
    esac
}

if (($# >= 5)); then
    results_dir="$5"
    mkdir -p "${results_dir}"
    set +e
    main "$@" 2>&1 | tee "${results_dir}/validation.log"
    result=${PIPESTATUS[0]}
    exit "${result}"
fi

main "$@"
