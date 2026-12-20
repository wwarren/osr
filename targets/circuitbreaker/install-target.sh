#!/usr/bin/env bash
# Run inside the Circuit Breaker CT. The upstream installer verifies release
# bundle signatures; keep this small wrapper tied to a published release tag.
set -Eeuo pipefail
# Only this wrapper's own files are private. The upstream installer runs under
# umask 022 (below): it assumes that umask, and its services run as the
# breaker account, which must read what it creates.
umask 077

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
CB_DEFAULT_VERSION=0.4.7
version=${CB_VERSION:-$CB_DEFAULT_VERSION}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'CB_VERSION must be a stable release version (for example 0.4.7).'
[[ $# -eq 0 || ( $# -eq 1 && $1 == --upgrade ) ]] || die 'Usage: bash install-target.sh [--upgrade]'
[[ $EUID == 0 ]] || die 'Run inside the CT as root.'
command -v curl >/dev/null || die 'curl is required.'
command -v openssl >/dev/null || die 'OpenSSL is required.'
if [[ ${1:-} == --upgrade ]] && command -v cb >/dev/null; then
  installed=$(cb version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)
  if [[ $installed == "$version" ]]; then
    printf 'Circuit Breaker %s is already installed; nothing to do.\n' "$version"
    cb status
    exit 0
  fi
fi

installer=$(mktemp /tmp/osr-circuitbreaker-install.XXXXXX)
trap 'rm -f -- "$installer"' EXIT
url="https://raw.githubusercontent.com/BlkLeg/CircuitBreaker/v${version}/install.sh"
curl --fail --show-error --silent --location --retry 3 --connect-timeout 10 --max-time 60 \
  --proto '=https' --tlsv1.2 "$url" -o "$installer"
[[ -s $installer ]] || die "The upstream installer is empty: $url"

args=(--unattended --version "$version")
if [[ ${1:-} == --upgrade ]]; then args+=(--upgrade); fi
( umask 022; bash "$installer" "${args[@]}" )
command -v cb >/dev/null || die 'Circuit Breaker installed, but cb is missing.'
cb status
