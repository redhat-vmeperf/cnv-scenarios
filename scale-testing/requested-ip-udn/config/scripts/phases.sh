# Phase checks for requested-ip-udn. Sourced by check.sh after lib.sh.
# shellcheck shell=bash
# namerefs point at caller arrays; shellcheck treats `local -n` as a string.
# shellcheck disable=SC2178

phase_vm_discovery() {
    local namespace="$1"
    local label_key="$2"
    local label_value="$3"
    local vm_count="$4"
    local -n _vms="$5"
    local -n _names="$6"
    local -n _count="$7"
    local -n _validations="$8"
    local -n _status="$9"

    echo
    echo "Phase 1: VM Discovery"
    echo "────────────────────────────────────"
    _vms=$(oc get vm -n "${namespace}" -l "${label_key}=${label_value}" -o json 2>/dev/null || true)
    _names=$(jq -r '.items[]?.metadata.name' <<<"${_vms}" 2>/dev/null || true)
    _count=$(jq -r '.items | length' <<<"${_vms}" 2>/dev/null || echo 0)
    _count="${_count:-0}"
    echo "  Expected VMs: ${vm_count}"
    echo "  Found VMs: ${_count}"
    local details
    details=$(jq -cn --argjson expected "${vm_count}" --argjson actual "${_count}" \
        '{expected: $expected, actual: $actual}')
    if [[ "${_count}" == "${vm_count}" ]]; then
        log_validation_checkpoint "vm_discovery" "PASS" "Found all ${_count} VMs"
        _validations+=("$(make_validation "vm_discovery" "PASS" "Found all ${_count} VMs" "${details}")")
    else
        log_validation_checkpoint "vm_discovery" "FAIL" "Expected ${vm_count}, found ${_count} VMs"
        _validations+=("$(make_validation "vm_discovery" "FAIL" \
            "Expected ${vm_count} VMs but found ${_count}" "${details}")")
        _status="FAILED"
    fi
}

compare_one_vm_ip() {
    local namespace="$1"
    local vm="$2"
    local udn_name="$3"
    local vm_json expected_ip vmi_json found_ip

    vm_json=$(oc get vm "${vm}" -n "${namespace}" -o json 2>/dev/null || true)
    expected_ip=$(annotation_ip "${vm_json}" "${udn_name}")
    expected_ip="${expected_ip%%/*}"
    vmi_json=$(oc get vmi "${vm}" -n "${namespace}" -o json 2>/dev/null || true)
    found_ip=$(vmi_ip "${vmi_json}" "${udn_name}")
    found_ip="${found_ip%%/*}"
    if [[ -n "${expected_ip}" && "${expected_ip}" == "${found_ip}" ]]; then
        echo "  PASS: ${vm} expected=${expected_ip} vmi=${found_ip}" >&2
        printf '%s' "${expected_ip}"
        return 0
    fi
    echo "  FAIL: ${vm} expected=${expected_ip:-<none>} vmi=${found_ip:-<none>}" >&2
    printf '%s' "${expected_ip}"
    return 1
}

phase_ip_match() {
    local namespace="$1"
    local udn_name="$2"
    local vm_names="$3"
    local actual_count="$4"
    local -n _expected="$5"
    local -n _validations="$6"
    local -n _status="$7"
    local pass=0 fail=0 vm expected_ip

    echo
    echo "Phase 2: VMI IP vs Annotation Match (P0)"
    echo "────────────────────────────────────"
    if [[ "${_status}" == "FAILED" ]]; then
        _validations+=("$(make_validation "ip_annotation_match" "SKIP" "Skipped: VM discovery failed")")
        return 0
    fi
    while IFS= read -r vm; do
        [[ -z "${vm}" ]] && continue
        if expected_ip=$(compare_one_vm_ip "${namespace}" "${vm}" "${udn_name}"); then
            pass=$((pass + 1))
        else
            fail=$((fail + 1))
        fi
        [[ -n "${expected_ip}" ]] && _expected+=("${expected_ip}")
    done <<<"${vm_names}"
    local details
    details=$(jq -cn --argjson pass "${pass}" --argjson fail "${fail}" '{pass: $pass, fail: $fail}')
    if ((fail == 0 && pass == actual_count)); then
        log_validation_checkpoint "ip_annotation_match" "PASS" "${pass}/${actual_count} IPs match"
        _validations+=("$(make_validation "ip_annotation_match" "PASS" \
            "${pass}/${actual_count} VMI IPs match annotation" "${details}")")
    else
        log_validation_checkpoint "ip_annotation_match" "FAIL" "${fail} mismatches"
        _validations+=("$(make_validation "ip_annotation_match" "FAIL" \
            "${fail}/${actual_count} VMI IPs do not match annotation" "${details}")")
        _status="FAILED"
    fi
}

phase_ipam() {
    local namespace="$1"
    local actual_count="$2"
    local expected_name="$3"
    local validations_name="$4"
    local status_name="$5"
    local -n _status="${status_name}"
    local -n _validations="${validations_name}"

    echo
    echo "Phase 3: IPAMClaim Status"
    echo "────────────────────────────────────"
    if [[ "${_status}" == "FAILED" ]]; then
        _validations+=("$(make_validation "ipamclaim_allocation" "SKIP" "Skipped: prior phase failed")")
        return 0
    fi
    record_ipam "${namespace}" "${actual_count}" "${expected_name}" \
        "${validations_name}" "${status_name}"
}

record_ipam() {
    local namespace="$1"
    local actual_count="$2"
    local -n _expected="$3"
    local -n _validations="$4"
    local -n _status="$5"
    local claims_json total_claims successful_claims allocated_ips
    local matched=0 missing expected_ip details

    claims_json=$(oc get ipamclaims -n "${namespace}" -o json 2>/dev/null || true)
    total_claims=$(jq -r '.items | length' <<<"${claims_json}" 2>/dev/null || echo 0)
    successful_claims=$(jq -r \
        '[.items[]? | select(any(.status.conditions[]?;
          .type == "IPsAllocated" and .status == "True"))] | length' \
        <<<"${claims_json}" 2>/dev/null || echo 0)
    allocated_ips=$(jq -r \
        '.items[]? | select(any(.status.conditions[]?;
         .type == "IPsAllocated" and .status == "True"))
         | .status.ips[]? | split("/")[0]' \
        <<<"${claims_json}" 2>/dev/null || true)
    total_claims="${total_claims:-0}"
    successful_claims="${successful_claims:-0}"
    missing=$((actual_count - ${#_expected[@]}))
    for expected_ip in "${_expected[@]}"; do
        if grep -Fxq -- "${expected_ip}" <<<"${allocated_ips}"; then
            matched=$((matched + 1))
        else
            missing=$((missing + 1))
        fi
    done
    echo "  Total IPAMClaims: ${total_claims}"
    echo "  Successful allocations: ${successful_claims}"
    echo "  Requested IPs in successful claims: ${matched}/${actual_count}"
    details=$(jq -cn \
        --argjson total "${total_claims}" \
        --argjson successful "${successful_claims}" \
        --argjson matched "${matched}" \
        --argjson missing "${missing}" \
        '{totalClaims: $total, successfulClaims: $successful, matched: $matched, missing: $missing}')
    if ((missing == 0 && matched == actual_count)); then
        log_validation_checkpoint "ipamclaim_allocation" "PASS" "All ${matched} requested IPs allocated"
        _validations+=("$(make_validation "ipamclaim_allocation" "PASS" \
            "All requested IPs have IPsAllocated=True" "${details}")")
    else
        log_validation_checkpoint "ipamclaim_allocation" "FAIL" "${missing} requested allocations missing"
        _validations+=("$(make_validation "ipamclaim_allocation" "FAIL" \
            "${missing}/${actual_count} requested IPs lack IPsAllocated=True" "${details}")")
        _status="FAILED"
    fi
}

validator_seconds() {
    local sample_size="$1"
    local max_ssh_retries="$2"
    local ssh_retry_delay_seconds="$3"
    local per_attempt secs

    per_attempt=$((ssh_retry_delay_seconds + 15))
    secs=$((sample_size * max_ssh_retries * per_attempt + 120))
    if ((secs < 900)); then
        secs=900
    fi
    if ((secs > 7200)); then
        secs=7200
    fi
    printf '%s' "${secs}"
}

ensure_validator() {
    local namespace="$1"
    local image="$2"
    local secs="$3"
    local pod="requested-ip-ssh-validator"

    oc delete pod "${pod}" -n "${namespace}" --ignore-not-found=true --wait=true >/dev/null 2>&1 || true
    if oc run "${pod}" -n "${namespace}" \
        --image="${image}" \
        --labels="app=requested-ip-ssh-validator" \
        --overrides="{\"spec\":{\"automountServiceAccountToken\":false,\"activeDeadlineSeconds\":${secs}}}" \
        --restart=Never --command -- sleep "${secs}" >/dev/null 2>&1 &&
        oc wait -n "${namespace}" --for=condition=Ready "pod/${pod}" --timeout=2m >/dev/null 2>&1; then
        echo "  Validator ready on primary UDN"
        return 0
    fi
    echo "  FAIL: in-UDN SSH validator pod did not become ready"
    return 1
}

ssh_guest_ips() {
    local namespace="$1"
    local pod="$2"
    local password="$3"
    local user="$4"
    local expected_ip="$5"
    local max_tries="$6"
    local delay="$7"
    local attempt=0 output="" ips="" last_err=""

    while ((attempt < max_tries)); do
        if output=$(remote_command_password_from_pod \
            "${namespace}" "${pod}" "${password}" "${user}" "${expected_ip}" \
            "(command -v ip >/dev/null 2>&1 && ip -4 -o addr show || busybox ip -4 -o addr show) | awk '{print \$4}' | cut -d/ -f1" 2>&1); then
            ips=$(tr -d '\r' <<<"${output}")
            if [[ -n "${ips}" ]]; then
                printf '%s' "${ips}"
                return 0
            fi
        else
            last_err=$(grep -v '^command terminated' <<<"${output}" | tail -1 || true)
        fi
        attempt=$((attempt + 1))
        if ((attempt < max_tries)); then
            sleep "${delay}"
        fi
    done
    if [[ -n "${last_err}" ]]; then
        printf '%s\n' "${last_err//VM_SSH_PASSWORD/secret}" >&2
    fi
    return 1
}

record_guest_phase() {
    local sample_size="$1"
    local pass="$2"
    local fail="$3"
    local unreachable="$4"
    local -n _validations="$5"
    local -n _status="$6"
    local details

    details=$(jq -cn \
        --argjson pass "${pass}" --argjson fail "${fail}" \
        --argjson unreachable "${unreachable}" \
        '{pass: $pass, fail: $fail, unreachable: $unreachable}')
    echo "  SSH Result: ${pass} pass, ${fail} fail, ${unreachable} unreachable"
    if ((fail > 0 || unreachable > 0)); then
        _validations+=("$(make_validation "guest_ip_validation" "FAIL" \
            "$((fail + unreachable))/${sample_size} guest IP checks failed" "${details}")")
        _status="FAILED"
    else
        _validations+=("$(make_validation "guest_ip_validation" "PASS" \
            "${pass}/${sample_size} VMs confirmed guest IP matches" "${details}")")
    fi
}

sample_guest_ips() {
    local namespace="$1"
    local udn_name="$2"
    local sample_vms="$3"
    local password="$4"
    local user="$5"
    local max_tries="$6"
    local delay="$7"
    local ready="$8"
    local -n _pass="$9"
    local -n _fail="${10}"
    local -n _unreach="${11}"
    local vm vm_json expected_ip guest_ips=""

    while IFS= read -r vm; do
        [[ -z "${vm}" ]] && continue
        vm_json=$(oc get vm "${vm}" -n "${namespace}" -o json 2>/dev/null || true)
        expected_ip=$(annotation_ip "${vm_json}" "${udn_name}")
        expected_ip="${expected_ip%%/*}"
        if [[ -z "${expected_ip}" ]]; then
            _fail=$((_fail + 1))
            echo "  FAIL: ${vm} missing expected IP annotation"
            continue
        fi
        guest_ips=""
        if [[ "${ready}" == "true" ]] &&
            guest_ips=$(ssh_guest_ips "${namespace}" "requested-ip-ssh-validator" \
                "${password}" "${user}" "${expected_ip}" "${max_tries}" "${delay}"); then
            :
        fi
        if grep -Fxq -- "${expected_ip}" <<<"${guest_ips}"; then
            _pass=$((_pass + 1))
            echo "  PASS: ${vm} guest IPs include expected=${expected_ip}"
        elif [[ -n "${guest_ips}" ]]; then
            _fail=$((_fail + 1))
            echo "  FAIL: ${vm} expected IP ${expected_ip} not found in guest"
        else
            _unreach=$((_unreach + 1))
            echo "  FAIL: ${vm} SSH unreachable"
        fi
    done <<<"${sample_vms}"
}

phase_guest() {
    local namespace="$1"
    local udn_name="$2"
    local vm_names="$3"
    local actual_count="$4"
    local validate_ssh="$5"
    local password="$6"
    local user="$7"
    local sample_percent="$8"
    local max_tries="$9"
    local delay="${10}"
    local image="${11}"
    local validations_name="${12}"
    local status_name="${13}"
    local -n _validations="${validations_name}"
    local -n _status="${status_name}"
    local sample_size sample_vms secs ready="false" pass=0 fail=0 unreachable=0

    echo
    echo "Phase 4: Guest OS IP via SSH (P1)"
    echo "────────────────────────────────────"
    if [[ "${validate_ssh}" != "true" || -z "${password}" || "${sample_percent}" == "0" ]]; then
        _validations+=("$(make_validation "guest_ip_validation" "SKIP" "SSH validation disabled")")
        return 0
    fi
    if [[ "${_status}" == "FAILED" ]]; then
        _validations+=("$(make_validation "guest_ip_validation" "SKIP" "Skipped: prior validation phase failed")")
        return 0
    fi
    sample_size=$(((actual_count * sample_percent + 99) / 100))
    sample_vms=$(head -n "${sample_size}" <<<"${vm_names}")
    secs=$(validator_seconds "${sample_size}" "${max_tries}" "${delay}")
    echo "  Sampling ${sample_size}/${actual_count} VMs for SSH validation"
    echo "  Validator lifetime: ${secs}s"
    if ensure_validator "${namespace}" "${image}" "${secs}"; then
        ready="true"
    fi
    sample_guest_ips "${namespace}" "${udn_name}" "${sample_vms}" \
        "${password}" "${user}" "${max_tries}" "${delay}" "${ready}" \
        pass fail unreachable
    oc delete pod "requested-ip-ssh-validator" -n "${namespace}" \
        --ignore-not-found=true --wait=false >/dev/null 2>&1 || true
    record_guest_phase "${sample_size}" "${pass}" "${fail}" "${unreachable}" \
        "${validations_name}" "${status_name}"
}
