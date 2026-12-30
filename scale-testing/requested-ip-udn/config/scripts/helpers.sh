#!/bin/bash

# Shared helpers for requested-ip-udn validation (sourced by check-bash.sh).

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

remote_command_password_from_pod() {
    local namespace="$1"
    local validator_pod="$2"
    local password="$3"
    local remote_user="$4"
    local guest_ip="$5"
    local command="$6"
    local output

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
