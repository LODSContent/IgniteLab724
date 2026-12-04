#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "${EUID}" -ne 0 ]]; then
    echo "This runner must execute as root." >&2
    exit 1
fi

config_path='/etc/azure-arc-lab.conf'
cron_path='/etc/cron.d/azure-arc-lab-onboarding'
log_path='/var/log/azure-arc-lab-onboarding.log'
state_dir='/var/lib/azure-arc-lab'
exit_code=1

if [[ ! -r "${config_path}" ]]; then
    echo "Configuration file was not found: ${config_path}" >&2
    exit 1
fi
# The bootstrap creates this root-only file from trusted operator parameters.
# shellcheck disable=SC1090
source "${config_path}"

install -d -o root -g root -m 0700 "${state_dir}"
touch "${log_path}"
chown root:root "${log_path}"
chmod 0600 "${log_path}"

log() {
    printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >> "${log_path}"
}

cleanup() {
    rm -f -- "${cron_path}"
    if command -v shred >/dev/null 2>&1; then
        shred -u -- "${config_path}" 2>/dev/null || rm -f -- "${config_path}"
    else
        rm -f -- "${config_path}"
    fi
}
trap cleanup EXIT

log 'Starting disposable Azure Arc lab onboarding.'

disable_walinuxagent() {
    local unit
    local found=0
    for unit in walinuxagent.service waagent.service; do
        if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files "${unit}" >/dev/null 2>&1; then
            found=1
            if ! systemctl disable --now "${unit}" >> "${log_path}" 2>&1; then
                log "Could not disable or stop ${unit}."
                return 1
            fi
        fi
    done
    if [[ "${found}" -eq 0 ]]; then
        log 'walinuxagent service was not found; continuing.'
    else
        log 'Disabled/stopped the detected walinuxagent service.'
    fi
}

block_imds() {
    if command -v iptables >/dev/null 2>&1; then
        if ! iptables -C OUTPUT -d 169.254.169.254 -j REJECT 2>/dev/null; then
            if ! iptables -I OUTPUT 1 -d 169.254.169.254 -j REJECT; then
                return 1
            fi
        fi
        log 'Added or confirmed iptables block for 169.254.169.254.'
    elif command -v ufw >/dev/null 2>&1; then
        if ! ufw --force enable >> "${log_path}" 2>&1 ||
            ! ufw deny out to 169.254.169.254 >> "${log_path}" 2>&1; then
            return 1
        fi
        log 'Added ufw block for 169.254.169.254.'
    else
        echo 'Neither iptables nor ufw is available; refusing to continue.' >&2
        return 1
    fi
}

install_agent() {
    local installer="${state_dir}/azcmagent-install.sh"
    if command -v curl >/dev/null 2>&1; then
        if ! curl --fail --silent --show-error --location --retry 3 \
            'https://aka.ms/azcmagent' -o "${installer}"; then
            return 1
        fi
    elif command -v wget >/dev/null 2>&1; then
        if ! wget --https-only -q -O "${installer}" \
            'https://aka.ms/azcmagent'; then
            return 1
        fi
    else
        echo 'curl or wget is required to install azcmagent.' >&2
        return 1
    fi
    chmod 0700 "${installer}"
    if ! "${installer}" >> "${log_path}" 2>&1; then
        rm -f -- "${installer}"
        return 1
    fi
    rm -f -- "${installer}"
}

connect_agent() {
    local agent
    agent="$(command -v azcmagent || true)"
    if [[ -z "${agent}" ]]; then
        echo 'azcmagent was not found after installation.' >&2
        return 1
    fi

    local -a args=(
        connect
        --access-token "${ARC_ACCESS_TOKEN}"
        --tenant-id "${ARC_TENANT_ID}"
        --subscription-id "${ARC_SUBSCRIPTION_ID}"
        --resource-group "${ARC_RESOURCE_GROUP}"
        --location "${ARC_LOCATION}"
    )
    if [[ -n "${ARC_TAGS}" ]]; then
        args+=(--tags "${ARC_TAGS}")
    fi

    log 'Running azcmagent connect; the access token is not logged.'
    "${agent}" "${args[@]}" >> "${log_path}" 2>&1
}

# Get an ARM access token from the Azure IMDS managed identity endpoint into ARC_ACCESS_TOKEN.
# client_id selects the user-assigned onboarding identity, not the system-assigned identity that the
# Machine Configuration prerequisites policy adds. This must run BEFORE block_imds.
get_access_token() {
    local -r token_url='http://169.254.169.254/metadata/identity/oauth2/token'
    local -r max_attempts=8
    local -r retry_seconds=10
    local attempt response http_code curl_rc token

    if [[ -z "${ARC_IDENTITY_CLIENT_ID:-}" ]]; then
        log 'ARC_IDENTITY_CLIENT_ID is missing from the configuration.'
        return 1
    fi
    if ! command -v curl >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
        log 'curl and python3 are required to request the onboarding identity token.'
        return 1
    fi

    for (( attempt = 1; attempt <= max_attempts; attempt++ )); do
        # The response body stays in memory; only the HTTP status and curl exit code are logged.
        curl_rc=0
        response="$(curl --silent --show-error --noproxy '*' \
            --connect-timeout 5 --max-time 20 \
            --header 'Metadata: true' \
            --get \
            --data-urlencode 'api-version=2018-02-01' \
            --data-urlencode 'resource=https://management.azure.com/' \
            --data-urlencode "client_id=${ARC_IDENTITY_CLIENT_ID}" \
            --write-out '\n%{http_code}' \
            "${token_url}" 2>> "${log_path}")" || curl_rc=$?
        http_code="${response##*$'\n'}"
        response="${response%$'\n'*}"

        if [[ "${curl_rc}" -eq 0 && "${http_code}" == '200' ]]; then
            token="$(printf '%s' "${response}" | python3 -I -c \
                'import json,sys; t=json.load(sys.stdin).get("access_token"); sys.stdout.write(t if isinstance(t, str) else "")' \
                2>/dev/null)" || token=''
            if [[ -n "${token}" ]]; then
                ARC_ACCESS_TOKEN="${token}"
                log "Acquired an access token for the onboarding identity on attempt ${attempt}; the token is not logged."
                return 0
            fi
            log "Token attempt ${attempt} of ${max_attempts} failed: the response did not contain an access token."
        else
            log "Token attempt ${attempt} of ${max_attempts} failed: HTTP ${http_code:-none}, curl exit ${curl_rc}."
        fi

        if (( attempt < max_attempts )); then
            sleep "${retry_seconds}"
        fi
    done

    log "Could not get an access token for the onboarding identity after ${max_attempts} attempts."
    return 1
}

ARC_ACCESS_TOKEN=''
if get_access_token && disable_walinuxagent && block_imds && install_agent && connect_agent; then
    log 'Azure Arc onboarding completed successfully.'
    exit_code=0
else
    log "Azure Arc onboarding failed with exit code ${exit_code}."
fi

exit "${exit_code}"
