#!/bin/bash
# Last step before the image is captured: removes everything that belongs to
# the build instance and not to the image.

set -euo pipefail

BUILD_DIR=/tmp/qdb-observability-build

remove_build_files() {
  rm -rf "$BUILD_DIR" /etc/apt/apt.conf.d/99qdb-observability-build
  apt-get clean
  rm -rf /var/lib/apt/lists/*
}

# An instance started from the image registers with SSM by itself.
reset_ssm_agent() {
  systemctl stop amazon-ssm-agent.service || true
  rm -rf /var/lib/amazon/ssm/*
}

# cloud-init then treats the first boot of the image as a first boot: it
# makes new SSH host keys and applies the user-data.
reset_cloud_init() {
  cloud-init clean --logs --machine-id --seed
}

remove_ssh_keys() {
  rm -f /etc/ssh/ssh_host_*
  find /root /home -name authorized_keys -delete
}

remove_logs_and_history() {
  journalctl --rotate
  journalctl --vacuum-time=1s
  find /var/log -type f -exec truncate -s 0 {} +
  find /root /home -name .bash_history -delete
}

remove_build_files
reset_ssm_agent
reset_cloud_init
remove_ssh_keys
remove_logs_and_history
sync
