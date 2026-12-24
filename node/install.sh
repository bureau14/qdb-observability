#!/bin/sh
# Installs the node-side collection component of qdb-observability.
#
# Run it as root while an image is built, for example from a Packer shell
# provisioner. It installs and enables, and starts nothing: at boot the
# component reads /etc/qdb-observability/node.env and stays idle without it.
#
# What it installs:
#   - Grafana Alloy, which ships host metrics, QuasarDB statistics, the
#     qdb_rest metrics and the logs to the monitoring server
#   - qdb-stats-collector, which reads the statistics of the local qdbd
#   - with --qdb-version, the QuasarDB C API library that the collector loads

set -eu

ALLOY_VERSION=1.23.0
QDB_VERSION=""
QDB_DOWNLOAD_BASE=https://download.quasar.ai/quasardb
COLLECTOR_USER=qdbobs
LIB=/usr/local/lib/qdb-observability

usage() {
  cat <<EOF
Usage: install.sh [--qdb-version X.Y.Z] [--alloy-version X.Y.Z]

  --qdb-version    QuasarDB version of the node. Installs the C API library of
                   that version, which the statistics collector needs. Leave
                   it out on a host that does not run qdbd.
  --alloy-version  Grafana Alloy version. Default: $ALLOY_VERSION
EOF
}

die() {
  echo "install.sh: $*" >&2
  exit 1
}

check_host() {
  [ "$(id -u)" = 0 ] || die "must run as root"
  # shellcheck source=/dev/null
  . /etc/os-release
  [ "$ID $VERSION_ID" = "debian 13" ] || die "only Debian 13 is supported"
}

# A fresh instance runs package jobs of its own, so wait for the lock.
apt_install() {
  apt-get -o DPkg::Lock::Timeout=300 install -y -q "$@"
}

install_alloy() {
  export DEBIAN_FRONTEND=noninteractive
  # The package lists of a fresh cloud image are empty.
  apt-get update -q
  apt_install ca-certificates curl python3
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL -o /etc/apt/keyrings/grafana.asc https://apt.grafana.com/gpg.key
  echo "deb [signed-by=/etc/apt/keyrings/grafana.asc] https://apt.grafana.com stable main" \
    >/etc/apt/sources.list.d/grafana.list
  apt-get update -q
  apt_install "alloy=$ALLOY_VERSION-1"
}

# Files under LIB are programs. Everything else is configuration.
mode_of() {
  case "$1" in
    "${LIB#/}"/*) echo 0755 ;;
    *) echo 0644 ;;
  esac
}

install_files() {
  (cd "$HERE/files" && find . -type f | sed 's|^\./||') | while read -r f; do
    install -D -o root -g root -m "$(mode_of "$f")" "$HERE/files/$f" "/$f"
  done
  install -d -m 0755 /etc/qdb-observability /etc/qdb-observability/alloy.d
}

# Only the shared library is taken from the package: not the static library,
# not the headers, and nothing is registered with dpkg.
install_qdb_api() {
  echo "$QDB_VERSION" | grep -Eq '^[0-9]+[.][0-9]+[.][0-9]+$' || die "bad --qdb-version: $QDB_VERSION"
  arch=$(dpkg --print-architecture)
  url=$QDB_DOWNLOAD_BASE/${QDB_VERSION%.*}/$QDB_VERSION/api/c/qdb-api_$QDB_VERSION.$arch.deb
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/qdb-api.deb" "$url"
  dpkg-deb --fsys-tarfile "$tmp/qdb-api.deb" | tar -x -C "$tmp" --wildcards '*/libqdb_api-*.so'
  install -o root -g root -m 0644 "$tmp"/usr/lib/libqdb_api-*.so "$LIB/libqdb_api.so"
  rm -rf "$tmp"
}

create_collector_user() {
  getent passwd "$COLLECTOR_USER" >/dev/null ||
    adduser --system --group --no-create-home --home /nonexistent --shell /usr/sbin/nologin "$COLLECTOR_USER"
}

enable_units() {
  systemctl daemon-reload
  systemctl enable qdb-observability-node.service qdb-stats-collector.service alloy.service
}

while [ $# -gt 0 ]; do
  case "$1" in
    --qdb-version) QDB_VERSION=$2; shift 2 ;;
    --alloy-version) ALLOY_VERSION=$2; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)

check_host
install_alloy
install_files
[ -z "$QDB_VERSION" ] || install_qdb_api
create_collector_user
enable_units

echo "install.sh: done. Settings go in /etc/qdb-observability/node.env"
