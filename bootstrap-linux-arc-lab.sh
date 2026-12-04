#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "${EUID}" -ne 0 ]]; then
    echo "This bootstrap must run as root." >&2
    exit 1
fi

runner_file=''
tenant_id=''
subscription_id=''
resource_group=''
location=''
identity_client_id=''
tags=''

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --runner-file) runner_file="$2"; shift 2 ;;
        --tenant-id) tenant_id="$2"; shift 2 ;;
        --subscription-id) subscription_id="$2"; shift 2 ;;
        --resource-group) resource_group="$2"; shift 2 ;;
        --location) location="$2"; shift 2 ;;
        --identity-client-id) identity_client_id="$2"; shift 2 ;;
        --tags) tags="$2"; shift 2 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

for required in runner_file tenant_id subscription_id resource_group location identity_client_id; do
    if [[ -z "${!required}" ]]; then
        echo "Missing required argument: --${required//_/-}" >&2
        exit 2
    fi
done

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
state_dir='/var/lib/azure-arc-lab'
runner_path='/usr/local/sbin/azure-arc-lab-onboarding.sh'
config_path='/etc/azure-arc-lab.conf'
cron_path='/etc/cron.d/azure-arc-lab-onboarding'
source_runner="${runner_file}"

if [[ ! -f "${source_runner}" ]]; then
    source_runner="${script_dir}/${runner_file##*/}"
fi
if [[ ! -f "${source_runner}" ]]; then
    echo "Runner script was not downloaded beside the bootstrap: ${runner_file}" >&2
    exit 1
fi

install -d -o root -g root -m 0700 "${state_dir}"
install -o root -g root -m 0700 "${source_runner}" "${runner_path}"

config_tmp="${state_dir}/arc-config.$$"
trap 'rm -f -- "${config_tmp}"' EXIT
{
    printf 'ARC_TENANT_ID=%q\n' "${tenant_id}"
    printf 'ARC_SUBSCRIPTION_ID=%q\n' "${subscription_id}"
    printf 'ARC_RESOURCE_GROUP=%q\n' "${resource_group}"
    printf 'ARC_LOCATION=%q\n' "${location}"
    printf 'ARC_IDENTITY_CLIENT_ID=%q\n' "${identity_client_id}"
    printf 'ARC_TAGS=%q\n' "${tags}"
} > "${config_tmp}"
install -o root -g root -m 0600 "${config_tmp}" "${config_path}"

cat > "${cron_path}" <<'CRON'
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
@reboot root /bin/bash -c 'sleep 120; exec /usr/local/sbin/azure-arc-lab-onboarding.sh'
CRON
chown root:root "${cron_path}"
chmod 0644 "${cron_path}"

# Do not disable walinuxagent here. The Custom Script Extension must finish first.
echo "Installed delayed one-shot cron trigger ${cron_path}."
# Schedule onboarding during the current boot. Keep cron as a reboot fallback.
if command -v systemd-run >/dev/null 2>&1; then
    systemd-run \
        --unit=azure-arc-lab-onboarding \
        --on-active=120s \
        --timer-property=AccuracySec=1s \
        "${runner_path}"

    echo "Scheduled onboarding in 120 seconds; cron remains as a reboot fallback."
else
    echo "systemd-run unavailable; onboarding will run after the next reboot."
fi
