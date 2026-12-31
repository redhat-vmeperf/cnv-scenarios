#!/bin/bash
# Helpers for requested-ip-udn validation. Sourced by check.sh.
# shellcheck shell=bash

log_validation_start() {
    local function_name="$1"
    echo "VALIDATION_START|function=${function_name}|timestamp=$(date -Iseconds)"
}

log_validation_checkpoint() {
    local name="$1"
    local status="$2"
    local message="${3:-}"
    echo "VALIDATION_CHECK|name=${name}|status=${status}|message=${message}"
}

log_validation_end() {
    local status="$1"
    local duration="$2"
    echo "VALIDATION_END|status=${status}|duration=${duration}"
}

make_validation() {
    local phase="$1"
    local status="$2"
    local message="$3"
    local details="${4:-}"

    if [[ -z "${details}" ]]; then
        details='{}'
    fi
    jq -cn \
        --arg phase "${phase}" \
        --arg status "${status}" \
        --arg message "${message}" \
        --argjson details "${details}" \
        '{phase: $phase, status: $status, message: $message, details: $details}'
}

save_validation_report() {
    local test_name="$1"
    local status="$2"
    local namespace="$3"
    local params_json="$4"
    local validations_json="$5"
    local results_dir="$6"
    local exit_code=0

    if [[ "${status}" == "FAILED" ]]; then
        exit_code=1
    fi
    mkdir -p "${results_dir}"
    jq -n \
        --arg testName "${test_name}" \
        --arg function "check_${test_name//-/_}" \
        --arg timestamp "$(date -Iseconds)" \
        --arg namespace "${namespace}" \
        --argjson parameters "${params_json}" \
        --arg overallStatus "${status}" \
        --argjson exitCode "${exit_code}" \
        --argjson validations "${validations_json}" \
        '{
            testName: $testName,
            function: $function,
            timestamp: $timestamp,
            namespace: $namespace,
            parameters: $parameters,
            overallStatus: $overallStatus,
            exitCode: $exitCode,
            validations: $validations
        }' >"${results_dir}/validation-${test_name}.json"
    echo "Validation report saved to: ${results_dir}/validation-${test_name}.json"
}

decode_b64_arg() {
    local encoded="$1"
    if [[ -z "${encoded}" ]]; then
        printf '%s' ""
        return 0
    fi
    printf '%s' "${encoded}" | base64 -d 2>/dev/null || printf '%s' ""
}

is_uint_in_range() {
    local value="$1"
    local minimum="$2"
    local maximum="$3"
    [[ "${value}" =~ ^[0-9]+$ ]] &&
        ((10#${value} >= minimum && 10#${value} <= maximum))
}

is_dns_label() {
    local value="$1"
    [[ "${value}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] && ((${#value} <= 63))
}

# /16 only, and the address must be the network address (host bits zero).
is_udn_subnet_slash16() {
    local cidr="$1"
    local addr prefix
    local o1 o2 o3 o4 extra

    [[ "${cidr}" == */16 ]] || return 1
    addr="${cidr%/*}"
    prefix="${cidr##*/}"
    [[ "${prefix}" == "16" ]] || return 1
    IFS=. read -r o1 o2 o3 o4 extra <<<"${addr}"
    [[ -z "${extra:-}" && "${o3}" == "0" && "${o4}" == "0" ]] &&
        is_uint_in_range "${o1:-x}" 0 255 &&
        is_uint_in_range "${o2:-x}" 0 255 &&
        is_uint_in_range "${o3:-x}" 0 255 &&
        is_uint_in_range "${o4:-x}" 0 255
}

is_safe_image_ref() {
    local image="$1"
    [[ "${image}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._:/-]*$ ]] && ((${#image} <= 253))
}

is_safe_user() {
    local user="$1"
    [[ "${user}" =~ ^[a-zA-Z0-9._-]+$ ]] && ((${#user} <= 64))
}

validate_ssh_fields() {
    local validate_ssh="$1"
    local ssh_sample_percent="$2"
    local max_ssh_retries="$3"
    local ssh_retry_delay_seconds="$4"
    local vm_user="$5"
    local ssh_validator_image="$6"

    if [[ "${validate_ssh}" != "true" && "${validate_ssh}" != "false" ]]; then
        echo "ERROR: validateSSH must be true or false"
        return 2
    fi
    if ! is_uint_in_range "${ssh_sample_percent}" 0 100; then
        echo "ERROR: sshSamplePercent must be between 0 and 100"
        return 2
    fi
    if ! is_uint_in_range "${max_ssh_retries}" 1 120; then
        echo "ERROR: maxSshRetries must be between 1 and 120"
        return 2
    fi
    if ! is_uint_in_range "${ssh_retry_delay_seconds}" 0 300; then
        echo "ERROR: sshRetryDelaySeconds must be between 0 and 300"
        return 2
    fi
    if ! is_safe_user "${vm_user}"; then
        echo "ERROR: vmUser must be a single token without spaces"
        return 2
    fi
    if ! is_safe_image_ref "${ssh_validator_image}"; then
        echo "ERROR: sshValidatorImage contains unsupported characters"
        return 2
    fi
}

validate_config() {
    local udn_name="$1"
    local vm_count="$2"
    local ip_offset="$3"
    local validate_ssh="$4"
    local ssh_sample_percent="$5"
    local max_ssh_retries="$6"
    local ssh_retry_delay_seconds="$7"
    local udn_subnet="$8"
    local vm_user="$9"
    local ssh_validator_image="${10}"

    if ! is_dns_label "${udn_name}"; then
        echo "ERROR: udnName must be a valid DNS label"
        return 2
    fi
    if ! is_uint_in_range "${vm_count}" 1 65000; then
        echo "ERROR: vmCount must be between 1 and 65000"
        return 2
    fi
    # Replica is 1-based, so the first address is 1+ipOffset. Gateway is .1.
    if ! is_uint_in_range "${ip_offset}" 2 65533; then
        echo "ERROR: ipOffset must be between 2 and 65533 (UDN gateway .1 is reserved)"
        return 2
    fi
    if ((10#${vm_count} + 10#${ip_offset} > 65534)); then
        echo "ERROR: vmCount + ipOffset must fit in IPv4 /16 host space"
        return 2
    fi
    if ! is_udn_subnet_slash16 "${udn_subnet}"; then
        echo "ERROR: udnSubnet must be a canonical IPv4 /16 CIDR (requested-IP math is /16-only)"
        return 2
    fi
    validate_ssh_fields "${validate_ssh}" "${ssh_sample_percent}" "${max_ssh_retries}" \
        "${ssh_retry_delay_seconds}" "${vm_user}" "${ssh_validator_image}"
}

remote_command_password_from_pod() {
    local namespace="$1"
    local validator_pod="$2"
    local password="$3"
    local remote_user="$4"
    local guest_ip="$5"
    local command="$6"
    local output

    # shellcheck disable=SC2016
    output=$(oc exec -n "${namespace}" "${validator_pod}" -- \
        env VM_SSH_PASSWORD="${password}" VM_SSH_USER="${remote_user}" \
        VM_SSH_HOST="${guest_ip}" VM_SSH_COMMAND="${command}" \
        sh -c '
            askpass_file=$(mktemp)
            trap '\''rm -f "${askpass_file}"'\'' EXIT
            printf '\''#!/bin/sh\nprintf "%%s\\n" "$VM_SSH_PASSWORD"\n'\'' > "${askpass_file}"
            chmod 700 "${askpass_file}"
            DISPLAY=:0 SSH_ASKPASS="${askpass_file}" SSH_ASKPASS_REQUIRE=force \
                setsid -w ssh \
                -o StrictHostKeyChecking=no \
                -o UserKnownHostsFile=/dev/null \
                -o PreferredAuthentications=password \
                -o PubkeyAuthentication=no \
                -o NumberOfPasswordPrompts=1 \
                -o ConnectTimeout=10 \
                -o LogLevel=ERROR \
                "${VM_SSH_USER}@${VM_SSH_HOST}" "${VM_SSH_COMMAND}"
        ' 2>&1)
    local ret=$?
    printf '%s\n' "${output}"
    return "${ret}"
}
