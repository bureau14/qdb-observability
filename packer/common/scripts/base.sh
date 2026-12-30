#!/bin/bash
# What every image of this repository starts with: current packages, automatic
# security updates and the SSM agent, through which operators get a shell.
#
# Environment: DEB_ARCH (arm64 or amd64).

set -euo pipefail

: "${DEB_ARCH:?}"

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_SUSPEND=1

SSM_AGENT_URL="https://s3.amazonaws.com/ec2-downloads-windows/SSMAgent/latest/debian_${DEB_ARCH}/amazon-ssm-agent.deb"
APT_BUILD_CONF=/etc/apt/apt.conf.d/99qdb-observability-build

# A fresh instance runs package jobs of its own. Every apt-get of the build
# waits for the package lock instead of failing on it. cleanup.sh removes
# the file again.
wait_for_package_lock() {
  echo 'DPkg::Lock::Timeout "300";' >"$APT_BUILD_CONF"
}

upgrade_packages() {
  # The package lists of a fresh cloud image are empty. By default a list
  # that cannot be fetched is only a warning.
  apt-get update -q --error-on=any
  apt-get upgrade -y -q
  apt-get install -y -q --no-install-recommends ca-certificates curl
}

install_ssm_agent() {
  d=$(mktemp -d)
  curl -fsSL -o "$d/amazon-ssm-agent.deb" "$SSM_AGENT_URL"
  apt-get install -y -q "$d/amazon-ssm-agent.deb"
  rm -rf "$d"
  systemctl enable amazon-ssm-agent.service
}

# A running instance installs Debian's security updates every day. Debian's
# own configuration also takes its other updates; apt adds the lists of all
# files together, so that list is cleared first.
configure_security_updates() {
  apt-get install -y -q --no-install-recommends unattended-upgrades
  printf '%s\n' \
    'APT::Periodic::Update-Package-Lists "1";' \
    'APT::Periodic::Unattended-Upgrade "1";' \
    '#clear Unattended-Upgrade::Origins-Pattern;' \
    'Unattended-Upgrade::Origins-Pattern:: "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";' \
    >/etc/apt/apt.conf.d/52qdb-observability-security-updates
  systemctl enable apt-daily.timer apt-daily-upgrade.timer
}

wait_for_package_lock
upgrade_packages
configure_security_updates
install_ssm_agent
