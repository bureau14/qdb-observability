#!/bin/bash
# Installs the fixture REST instance: qdb_rest, qdbsh for the direct
# workload, the node component of qdb-observability, and the first-boot
# configuration and workloads of the fixture.
#
# Environment: DEB_ARCH, QDB_VERSION.

set -euo pipefail

: "${DEB_ARCH:?}" "${QDB_VERSION:?}"

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_SUSPEND=1

BUILD_DIR=/tmp/qdb-observability-build
DOWNLOADS=https://download.quasar.ai/quasardb/${QDB_VERSION%.*}/$QDB_VERSION

# install_qdb_package DIRECTORY NAME
install_qdb_package() {
  d=$(mktemp -d)
  curl -fsSL -o "$d/$2.deb" "$DOWNLOADS/$1/$2_$QDB_VERSION.$DEB_ARCH.deb"
  apt-get install -y -q "$d/$2.deb"
  rm -rf "$d"
}

install_quasardb() {
  install_qdb_package api/c qdb-api
  install_qdb_package utils qdb-utils
  install_qdb_package rest qdb-rest
}

# The package starts qdb_rest against a cluster on this host. The fixture
# writes the configuration at first boot instead.
reset_quasardb() {
  systemctl stop qdb_rest.service
  rm -f /etc/qdb/qdb_rest.yaml
  rm -rf /var/log/qdb/*
}

# This is all that a QuasarDB image build does to become observable.
install_node_component() {
  bash "$BUILD_DIR/node/install.sh"
}

# The two workloads run as this user. rest-configure gives it the workload
# key, and the keys of qdb_rest stay with the user qdb.
create_workload_user() {
  adduser --system --group --no-create-home --home /nonexistent --shell /usr/sbin/nologin qdbworkload
}

install_fixture() {
  # awscli: the fixture reads the keys of the cluster from Secrets Manager.
  apt-get install -y -q --no-install-recommends awscli python3
  cp -r "$BUILD_DIR/files/." /
  chmod 0755 /usr/local/lib/qdb-fixture/*
  install -d -m 0755 /etc/qdb-fixture
  systemctl daemon-reload
  systemctl enable qdb-fixture.service qdb_rest.service \
    qdb-fixture-workload-direct.service qdb-fixture-workload-rest.service
}

install_quasardb
reset_quasardb
install_node_component
create_workload_user
install_fixture
