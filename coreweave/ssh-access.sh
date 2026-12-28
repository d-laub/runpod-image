#!/usr/bin/env bash
# Allow SSH to the dev pod from one IPv4 address, bypassing the konnectivity
# tunnel. Re-run when your IP changes or the pod is recreated.
#
#   coreweave/ssh-access.sh [IPV4]    # default: this machine's public IP
#
# Only talks to the API server, so it works while the tunnel is down. The one
# exception is saving the pod's SSH host key, which is skipped with a warning.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
known_hosts=~/.ssh/known_hosts_coreweave-dev
k() { kubectl --request-timeout=15s "$@"; }

ip=${1:-$(curl -4fsS -m 10 https://checkip.amazonaws.com)}
if [[ ! $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    echo "not an IPv4 address: $ip" >&2
    exit 1
fi

# Pods created before dev-pod.yaml had this label need it for the selector.
k label pod dev app.kubernetes.io/name=dev --overwrite >/dev/null
k patch --local -f "$here/ssh-service.yaml" -o yaml \
    -p "{\"spec\":{\"loadBalancerSourceRanges\":[\"$ip/32\"]}}" | k apply -f -

if key=$(k exec dev -- cat /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null); then
    mkdir -p ~/.ssh
    echo "coreweave-dev $key" >"$known_hosts"
else
    echo "warning: tunnel down, couldn't refresh the pod's host key in $known_hosts" >&2
fi

addr=
for _ in $(seq 20); do
    addr=$(k get svc dev-ssh -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
    [[ -n $addr ]] && break
    sleep 2
done
if [[ -z $addr ]]; then
    echo "no public IP assigned yet; see: kubectl describe svc dev-ssh" >&2
    exit 1
fi

cat <<CONFIG
SSH allowed from $ip only. ~/.ssh/config entry:

Host coreweave-dev
    HostName $addr
    User root
    HostKeyAlias coreweave-dev
    UserKnownHostsFile $known_hosts
    StrictHostKeyChecking yes
CONFIG
