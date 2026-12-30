#!/bin/bash

is_uint_in_range() {
    local value="$1"
    local minimum="$2"
    local maximum="$3"
    [[ "${value}" =~ ^[0-9]+$ ]] &&
        ((10#${value} >= minimum && 10#${value} <= maximum))
}

is_ipv4_prefix() {
    local prefix="$1"
    local first second third extra
    IFS=. read -r first second third extra <<<"${prefix}"

    [[ -z "${extra:-}" ]] &&
        is_uint_in_range "${first:-x}" 0 255 &&
        is_uint_in_range "${second:-x}" 0 255 &&
        is_uint_in_range "${third:-x}" 0 255
}

# Supported topology: Layer2 Primary UDN with a /16 CIDR only.
# Requested IPs are <octet0>.<octet1>.(n/256).(n%256) with n=Replica+ipOffset.
is_udn_subnet_slash16() {
    local cidr="$1"
    local addr prefix
    local o1 o2 o3 o4 extra

    [[ "${cidr}" == */16 ]] || return 1
    addr="${cidr%/*}"
    prefix="${cidr##*/}"
    [[ "${prefix}" == "16" ]] || return 1
    IFS=. read -r o1 o2 o3 o4 extra <<<"${addr}"
    [[ -z "${extra:-}" ]] &&
        is_uint_in_range "${o1:-x}" 0 255 &&
        is_uint_in_range "${o2:-x}" 0 255 &&
        is_uint_in_range "${o3:-x}" 0 255 &&
        is_uint_in_range "${o4:-x}" 0 255
}

validate_config() {
    local udn_name="$1"
    local vm_count="$2"
    local ip_offset="$3"
    local subnet_prefix="$4"
    local validate_ssh="$5"
    local ssh_sample_percent="$6"
    local max_ssh_retries="$7"
    local ssh_retry_delay_seconds="$8"
    local udn_subnet="${9:-}"

    if [[ ! "${udn_name}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] ||
        ((${#udn_name} > 63)); then
        echo "ERROR: udnName must be a valid DNS label"
        return 2
    fi
    if ! is_uint_in_range "${vm_count}" 1 65000; then
        echo "ERROR: vmCount must be between 1 and 65000"
        return 2
    fi
    if ! is_uint_in_range "${ip_offset}" 1 254; then
        echo "ERROR: ipOffset must be between 1 and 254"
        return 2
    fi
    if ((10#${vm_count} + 10#${ip_offset} > 65534)); then
        echo "ERROR: vmCount + ipOffset must fit in IPv4 /16 host space"
        return 2
    fi
    # subnetPrefix kept for backward compat (first three octets); /16 uses first two + computed last two
    if ! is_ipv4_prefix "${subnet_prefix}"; then
        echo "ERROR: subnetPrefix must contain three valid IPv4 octets"
        return 2
    fi
    if [[ -n "${udn_subnet}" ]] && ! is_udn_subnet_slash16 "${udn_subnet}"; then
        echo "ERROR: udnSubnet must be an IPv4 /16 CIDR (requested-IP math is /16-only)"
        return 2
    fi
    if [[ -n "${udn_subnet}" ]]; then
        local net="${udn_subnet%/*}"
        local s1 s2
        IFS=. read -r s1 s2 _ <<<"${net}"
        local p1 p2
        IFS=. read -r p1 p2 _ <<<"${subnet_prefix}"
        if [[ "${s1}" != "${p1}" || "${s2}" != "${p2}" ]]; then
            echo "ERROR: subnetPrefix first two octets must match udnSubnet"
            return 2
        fi
    fi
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
}
