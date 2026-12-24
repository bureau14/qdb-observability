#!/bin/bash
# Installs a fixture qdbd node: the QuasarDB packages, the node component of
# qdb-observability, and the first-boot configuration of the fixture.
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
  echo "qdb-server qdb-server/security boolean true" | debconf-set-selections
  install_qdb_package api/c qdb-api
  install_qdb_package server qdb-server
  install_qdb_package utils qdb-utils
}

# The package starts qdbd with keys and a node of its own. Every node of the
# fixture gets the keys of its cluster at first boot instead.
reset_quasardb() {
  systemctl stop qdbd.service
  rm -f /etc/qdb/qdbd.conf /etc/qdb/users.conf /etc/qdb/*.key /usr/share/qdb/cluster_public.key
  find /var/lib/qdb /var/log/qdb -mindepth 1 -delete
}

# This is all that a QuasarDB image build does to become observable.
install_node_component() {
  bash "$BUILD_DIR/node/install.sh" --qdb-version "$QDB_VERSION"
}

install_fixture() {
  # awscli: the fixture and the node component read their keys from
  # Secrets Manager.
  apt-get install -y -q --no-install-recommends awscli python3
  cp -r "$BUILD_DIR/files/." /
  chmod 0755 /usr/local/lib/qdb-fixture/*
  install -d -m 0755 /etc/qdb-fixture
  systemctl daemon-reload
  systemctl enable qdb-fixture.service qdbd.service
}

install_quasardb
reset_quasardb
install_node_component
install_fixture
