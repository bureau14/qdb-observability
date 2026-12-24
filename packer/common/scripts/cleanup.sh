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

# An instance started from the image registers with SSM by itself. An agent
# that still runs could write its registration again, so a stop that fails
# fails the build.
reset_ssm_agent() {
  systemctl stop amazon-ssm-agent.service
  rm -rf /var/lib/amazon/ssm/*
}

# Instances must not share a seed. The service writes a new one when it
# stops, also at the shutdown before the capture, so it is stopped first.
remove_random_seed() {
  systemctl stop systemd-random-seed.service
  rm -f /var/lib/systemd/random-seed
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

# From here on the journal goes to /run, which the image does not contain. The
# directory stays: with it an instance keeps its journal on disk.
remove_logs_and_history() {
  journalctl --relinquish-var
  if [ -d /var/log/journal ]; then find /var/log/journal -mindepth 1 -delete; fi
  find /var/log -type f -exec truncate -s 0 {} +
  find /root /home -name .bash_history -delete
}

remove_build_files
reset_ssm_agent
reset_cloud_init
remove_random_seed
remove_ssh_keys
remove_logs_and_history
sync
