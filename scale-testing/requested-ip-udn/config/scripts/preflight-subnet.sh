#!/bin/bash
# Subnet preflight for requested-ip-udn.
# Called by setup_requested_ip_udn before kube-burner creates the UDN.
# CIDR containment uses python3 (stdlib ipaddress); jq cannot do it.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAP_PY="${SCRIPT_DIR}/cidr_overlap.py"
MIN_IP_OFFSET=2
MAX_HOST=65534

read_var() {
    local key="$1"
    local file="$2"
    local default="${3:-}"
    local raw

    raw=$(grep -E "^${key}:" "${file}" 2>/dev/null | head -1 | cut -d: -f2- || true)
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    raw="${raw#\"}"
    raw="${raw%\"}"
    raw="${raw#\'}"
    raw="${raw%\'}"
    if [[ -z "${raw}" ]]; then
        printf '%s' "${default}"
    else
        printf '%s' "${raw}"
    fi
}

is_uint() {
    local value="$1"
    [[ "${value}" =~ ^[0-9]+$ ]]
}

write_failed_report() {
    local report_dir="$1"
    local namespace="$2"
    local message="$3"
    local details="$4"
    local udn_subnet="$5"
    local ip_offset="$6"
    local allow="$7"

    mkdir -p "${report_dir}"
    jq -n \
        --arg timestamp "$(date -Iseconds)" \
        --arg namespace "${namespace}" \
        --arg message "${message}" \
        --arg udnSubnet "${udn_subnet}" \
        --arg ipOffset "${ip_offset}" \
        --arg allowSubnetOverlap "${allow}" \
        --argjson details "${details}" \
        '{
            testName: "requested-ip-udn",
            function: "check_requested_ip_udn",
            timestamp: $timestamp,
            namespace: $namespace,
            parameters: {
                udnSubnet: $udnSubnet,
                ipOffset: $ipOffset,
                allowSubnetOverlap: $allowSubnetOverlap
            },
            overallStatus: "FAILED",
            exitCode: 1,
            validations: [{
                phase: "subnet_preflight",
                status: "FAIL",
                message: $message,
                details: $details
            }]
        }' >"${report_dir}/validation-requested-ip-udn.json"
    echo "Validation report saved to: ${report_dir}/validation-requested-ip-udn.json"
}

fail_preflight() {
    local report_dir="$1"
    local namespace="$2"
    local message="$3"
    local details="$4"
    local udn_subnet="$5"
    local ip_offset="$6"
    local allow="$7"

    echo "ERROR: [requested-ip-udn] ${message}" >&2
    write_failed_report "${report_dir}" "${namespace}" "${message}" "${details}" \
        "${udn_subnet}" "${ip_offset}" "${allow}"
    return 1
}

# Optional discovery: soft-fail to {} (UDN/NAD/KubeVirt lists may be empty or missing CRDs).
capture_json() {
    local dest="$1"
    shift
    if "$@" >"${dest}" 2>/dev/null; then
        return 0
    fi
    echo '{}' >"${dest}"
    return 0
}

# Required discovery: fail closed when oc cannot read cluster networks / nodes.
capture_json_required() {
    local dest="$1"
    shift
    if "$@" >"${dest}" 2>/dev/null && jq -e 'type == "object"' "${dest}" >/dev/null 2>&1; then
        return 0
    fi
    echo '{}' >"${dest}"
    return 1
}

check_numeric_config() {
    local vm_count="$1"
    local ip_offset="$2"
    local allow="$3"

    if ! is_uint "${vm_count}"; then
        echo "vmCount must be an integer"
        return 1
    fi
    if ! is_uint "${ip_offset}" || ((10#${ip_offset} < MIN_IP_OFFSET || 10#${ip_offset} > 65533)); then
        echo "ipOffset must be between ${MIN_IP_OFFSET} and 65533 (UDN gateway .1 is reserved; Replica starts at 1)"
        return 1
    fi
    if ((10#${vm_count} + 10#${ip_offset} > MAX_HOST)); then
        echo "vmCount + ipOffset must fit in the IPv4 /16 host space"
        return 1
    fi
    if [[ "${allow}" != "true" && "${allow}" != "false" ]]; then
        echo "allowSubnetOverlap must be true or false"
        return 1
    fi
}

collect_inputs() {
    local dir="$1"

    if ! capture_json_required "${dir}/network.json" \
        oc get network.config.openshift.io cluster -o json; then
        echo "failed to read network.config.openshift.io/cluster"
        return 1
    fi
    if ! capture_json_required "${dir}/nodes.json" oc get nodes -o json; then
        echo "failed to read nodes"
        return 1
    fi
    capture_json "${dir}/udns.json" oc get userdefinednetworks -A -o json
    capture_json "${dir}/cudns.json" oc get clusteruserdefinednetworks -o json
    capture_json "${dir}/nads.json" oc get net-attach-def -A -o json
    capture_json "${dir}/kubevirt.json" oc get kubevirt -A -o json
    if ! oc get cm -n openshift-ovn-kubernetes ovnkube-config \
        -o jsonpath='{.data.ovnkube\.conf}' >"${dir}/ovn.conf" 2>/dev/null; then
        : >"${dir}/ovn.conf"
    fi
    return 0
}

nmstate_present() {
    oc api-resources --api-group=nmstate.io -o name 2>/dev/null | grep -q '^nodenetworkstates'
}

run_python() {
    local dir="$1"
    local candidate="$2"
    local udn_name="$3"
    local namespace="$4"
    local nmstate_flag=()

    if [[ "${5}" == "true" ]]; then
        nmstate_flag=(--nmstate-present)
    fi
    python3 "${OVERLAP_PY}" \
        --candidate "${candidate}" \
        --udn-name "${udn_name}" \
        --namespace "${namespace}" \
        --network "${dir}/network.json" \
        --nodes "${dir}/nodes.json" \
        --udns "${dir}/udns.json" \
        --cudns "${dir}/cudns.json" \
        --nads "${dir}/nads.json" \
        --kubevirt "${dir}/kubevirt.json" \
        --ovn-conf "${dir}/ovn.conf" \
        --nmstate "${dir}/nmstate.json" \
        "${nmstate_flag[@]}"
}

apply_overlap_policy() {
    local analysis="$1"
    local allow="$2"
    local cluster_count physical_count nmstate_flag

    cluster_count=$(jq -r '.clusterOverlaps | length' <<<"${analysis}")
    physical_count=$(jq -r '.physicalOverlaps | length' <<<"${analysis}")
    nmstate_flag=$(jq -r '.nmstatePresent' <<<"${analysis}")

    if ((cluster_count > 0)); then
        jq -r '.clusterOverlaps[] | "  cluster overlap: \(.cidr) (\(.source))"' <<<"${analysis}" >&2
        echo "udnSubnet overlaps a cluster network; choose another /16 (allowSubnetOverlap does not bypass this)"
        return 1
    fi
    if [[ "${nmstate_flag}" != "true" ]]; then
        echo "WARN: [requested-ip-udn] NMState NodeNetworkState is unavailable; only node annotations were checked for physical overlap" >&2
    fi
    # Always evaluate physicalOverlaps (node-primary-ifaddr / host-cidrs), even without NMState.
    if ((physical_count > 0)); then
        jq -r '.physicalOverlaps[] | "  physical overlap: \(.cidr) (\(.source))"' <<<"${analysis}" >&2
        if [[ "${allow}" == "true" ]]; then
            echo "WARN: [requested-ip-udn] physical overlap allowed by allowSubnetOverlap=true" >&2
        else
            echo "udnSubnet overlaps a node interface; set allowSubnetOverlap=true to proceed anyway"
            return 1
        fi
    fi
}

finish_analysis() {
    local analysis="$1"
    local allow="$2"
    local report_dir="$3"
    local namespace="$4"
    local udn_subnet="$5"
    local ip_offset="$6"
    local message details

    if [[ "$(jq -r '.ok' <<<"${analysis}")" != "true" ]]; then
        message=$(jq -r '.error' <<<"${analysis}")
        details=$(jq -cn --arg udnSubnet "${udn_subnet}" '{udnSubnet: $udnSubnet}')
        fail_preflight "${report_dir}" "${namespace}" "${message}" "${details}" \
            "${udn_subnet}" "${ip_offset}" "${allow}"
        return 1
    fi
    if ! message=$(apply_overlap_policy "${analysis}" "${allow}"); then
        details=$(jq -c '{clusterOverlaps, physicalOverlaps, nmstatePresent}' <<<"${analysis}")
        fail_preflight "${report_dir}" "${namespace}" "${message}" "${details}" \
            "${udn_subnet}" "${ip_offset}" "${allow}"
        return 1
    fi
}

# shellcheck disable=SC2034
load_preflight_vars() {
    local vars_file="$1"
    local -n o_subnet="$2"
    local -n o_name="$3"
    local -n o_ns="$4"
    local -n o_count="$5"
    local -n o_offset="$6"
    local -n o_allow="$7"
    local -n o_dir="$8"
    local results_path run_ts

    o_subnet=$(read_var udnSubnet "${vars_file}" "")
    o_name=$(read_var udnName "${vars_file}" "scale-test-udn")
    o_ns=$(read_var testNamespace "${vars_file}" "")
    o_count=$(read_var vmCount "${vars_file}" "0")
    o_offset=$(read_var ipOffset "${vars_file}" "0")
    o_allow=$(read_var allowSubnetOverlap "${vars_file}" "false")
    results_path=$(read_var resultsPath "${vars_file}" "/tmp/kube-burner-results/requested-ip-udn")
    run_ts=$(read_var runTimestamp "${vars_file}" "run-default")
    o_dir="${results_path}/${run_ts}"
}

reject_bad_numbers() {
    local vm_count="$1"
    local ip_offset="$2"
    local allow="$3"
    local report_dir="$4"
    local namespace="$5"
    local udn_subnet="$6"
    local message details

    if message=$(check_numeric_config "${vm_count}" "${ip_offset}" "${allow}"); then
        return 0
    fi
    details=$(jq -n --arg vmCount "${vm_count}" --arg ipOffset "${ip_offset}" \
        '{vmCount: $vmCount, ipOffset: $ipOffset}')
    fail_preflight "${report_dir}" "${namespace}" "${message}" "${details}" \
        "${udn_subnet}" "${ip_offset}" "${allow}"
    return 1
}

require_cluster_access() {
    local report_dir="$1"
    local namespace="$2"
    local udn_subnet="$3"
    local ip_offset="$4"
    local allow="$5"

    command -v python3 >/dev/null 2>&1 || {
        echo "ERROR: [requested-ip-udn] python3 is required (stdlib ipaddress) for CIDR preflight" >&2
        return 1
    }
    command -v oc >/dev/null 2>&1 || {
        echo "ERROR: [requested-ip-udn] oc is required for subnet preflight" >&2
        return 1
    }
    if oc whoami >/dev/null 2>&1; then
        return 0
    fi
    fail_preflight "${report_dir}" "${namespace}" \
        "oc is not logged in; cannot compare udnSubnet with cluster networks" \
        '{"reason":"oc-auth"}' "${udn_subnet}" "${ip_offset}" "${allow}"
    return 1
}

preflight_main() {
    local vars_file="$1"
    local udn_subnet udn_name namespace vm_count ip_offset allow
    local report_dir analysis
    local work has_nmstate="false"

    [[ -f "${vars_file}" ]] || {
        echo "ERROR: [requested-ip-udn] vars file not found: ${vars_file}" >&2
        return 1
    }
    load_preflight_vars "${vars_file}" udn_subnet udn_name namespace \
        vm_count ip_offset allow report_dir
    reject_bad_numbers "${vm_count}" "${ip_offset}" "${allow}" \
        "${report_dir}" "${namespace}" "${udn_subnet}" || return 1
    require_cluster_access "${report_dir}" "${namespace}" "${udn_subnet}" \
        "${ip_offset}" "${allow}" || return 1

    work=$(mktemp -d)
    trap 'rm -rf "${work}"' RETURN
    if ! collect_msg=$(collect_inputs "${work}"); then
        details=$(jq -cn --arg reason "${collect_msg:-discovery}" '{reason: $reason}')
        fail_preflight "${report_dir}" "${namespace}" \
            "required network discovery failed: ${collect_msg:-unknown}; refusing to continue with empty inventory" \
            "${details}" "${udn_subnet}" "${ip_offset}" "${allow}"
        return 1
    fi
    if nmstate_present; then
        has_nmstate="true"
        capture_json "${work}/nmstate.json" oc get nodenetworkstates.nmstate.io -o json
    else
        echo '{}' >"${work}/nmstate.json"
    fi

    if ! analysis=$(run_python "${work}" "${udn_subnet}" "${udn_name}" "${namespace}" "${has_nmstate}"); then
        details='{"reason":"python"}'
        fail_preflight "${report_dir}" "${namespace}" \
            "CIDR overlap check failed (python3 ipaddress)" \
            "${details}" "${udn_subnet}" "${ip_offset}" "${allow}"
        return 1
    fi
    finish_analysis "${analysis}" "${allow}" "${report_dir}" "${namespace}" \
        "${udn_subnet}" "${ip_offset}"

    echo "[requested-ip-udn] udnSubnet=${udn_subnet} ipOffset=${ip_offset} preflight OK"
    return 0
}

self_test() {
    python3 "${OVERLAP_PY}" --self-test
    local tmp vars report
    tmp=$(mktemp -d)
    vars="${tmp}/vars.yml"
    cat >"${vars}" <<EOF
testNamespace: "demo-ns"
udnName: "scale-test-udn"
udnSubnet: "172.16.0.0/16"
ipOffset: 1
vmCount: 2
allowSubnetOverlap: "false"
resultsPath: "${tmp}/results"
runTimestamp: "run-test"
EOF
    if bash "${BASH_SOURCE[0]}" "${vars}"; then
        echo "self-test expected ipOffset=1 to fail" >&2
        return 1
    fi
    report="${tmp}/results/run-test/validation-requested-ip-udn.json"
    [[ -f "${report}" ]] || {
        echo "self-test missing failure report" >&2
        return 1
    }
    jq -e '.overallStatus == "FAILED" and .validations[0].phase == "subnet_preflight"' "${report}" >/dev/null
    rm -rf "${tmp}"
    echo "preflight self-test PASS"
}

if [[ "${1:-}" == "--self-test" ]]; then
    self_test
    exit $?
fi

if [[ $# -ne 1 ]]; then
    echo "Usage: $0 <vars-file> | --self-test" >&2
    exit 2
fi

preflight_main "$1"
