#!/bin/sh
# Installs the node-side collection component of qdb-observability.
#
# Run it as root while an image is built, for example from a Packer shell
# provisioner. It installs and enables, and starts nothing: at boot the
# component reads /etc/qdb-observability/node.env and stays idle without it.
# Running it again updates the installation. It refuses a host with an Alloy
# setup or an account of the collector's name that is not its own.
#
# What it installs:
#   - Grafana Alloy, which ships host metrics, QuasarDB statistics, the
#     qdb_rest metrics and the logs to the monitoring server
#   - qdb-stats-collector, which reads the statistics of the local qdbd
#   - with --qdb-version, the QuasarDB C API library that the collector loads
#   - a timer that fetches the token and the CA for the pushes, and the aws
#     command, which reads them and the monitoring user's key from their secrets

set -eu
umask 022

ALLOY_VERSION=1.23.0
QDB_VERSION=""
QDB_DOWNLOAD_BASE=https://download.quasar.ai/quasardb
COLLECTOR_USER=qdbobs
LIB=/usr/local/lib/qdb-observability
ALLOY_OVERRIDE=/etc/systemd/system/alloy.service.d/qdb-observability.conf

# Every file of files/ that is installed, at the same path on the host. It is
# a list, so that a missing file stops the build and a stray one stays out.
FILES="
etc/systemd/system/alloy.service.d/qdb-observability.conf
etc/systemd/system/qdb-observability-node.service
etc/systemd/system/qdb-observability-push-credential.service
etc/systemd/system/qdb-observability-push-credential.timer
etc/systemd/system/qdb-stats-collector.service
usr/local/lib/qdb-observability/node-configure
usr/local/lib/qdb-observability/qdb_stats_collector.py
usr/local/share/qdb-observability/alloy/base.alloy
usr/local/share/qdb-observability/alloy/qdbd.alloy
usr/local/share/qdb-observability/alloy/rest.alloy
"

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

check_files() {
  for f in $FILES; do
    [ -f "$HERE/files/$f" ] || die "$HERE/files/$f is missing"
  done
}

# This component replaces the command line of the Alloy service, which would
# switch off a configuration that somebody else made. LIB exists when an
# earlier run of this script came as far as installing Alloy.
refuse_foreign_alloy() {
  for f in /etc/systemd/system/alloy.service /etc/systemd/system/alloy.service.d/*; do
    [ ! -e "$f" ] || [ "$f" = "$ALLOY_OVERRIDE" ] || die "$f overrides the Alloy service and is not from this component"
  done
  [ -d "$LIB" ] || [ ! -e /etc/alloy/config.alloy ] ||
    die "this host already has an Alloy configuration, /etc/alloy/config.alloy, that is not from this component"
}

# The account gets the monitoring user's key, so nobody may log in with it.
refuse_foreign_account() {
  account=$(getent passwd "$COLLECTOR_USER") || return 0
  uid=$(echo "$account" | cut -d: -f3)
  shell=$(echo "$account" | cut -d: -f7)
  [ "$uid" -gt 0 ] && [ "$uid" -lt 1000 ] || die "the account $COLLECTOR_USER exists and is not a system account"
  case "$shell" in
    */nologin | */false) ;;
    *) die "the account $COLLECTOR_USER exists and has the login shell $shell" ;;
  esac
}

# A list that cannot be fetched is an error: apt would go on with an old one.
apt_update() {
  apt-get update -q --error-on=any
}

# A fresh instance runs package jobs of its own, so wait for the lock.
apt_install() {
  apt-get -o DPkg::Lock::Timeout=300 install -y -q "$@"
}

# The package lists of a fresh cloud image are empty.
install_prerequisites() {
  export DEBIAN_FRONTEND=noninteractive
  apt_update
  apt_install --no-install-recommends ca-certificates curl python3 awscli
}

# download URL FILE
download() {
  curl -fsSL --connect-timeout 10 --max-time 600 --retry 3 -o "$2" "$1" || die "cannot download $1"
}

# place FILE DESTINATION
# The destination is the old file or the whole new one, never a part.
place() {
  install -o root -g root -m 0644 "$1" "$2.new"
  mv -f "$2.new" "$2"
}

download_alloy_key() {
  download https://apt.grafana.com/gpg.key "$WORK/grafana.asc"
  grep -q 'END PGP PUBLIC KEY BLOCK' "$WORK/grafana.asc" || die "the key of the Grafana repository is not complete"
}

install_alloy() {
  install -d -m 0755 /etc/apt/keyrings
  place "$WORK/grafana.asc" /etc/apt/keyrings/grafana.asc
  echo "deb [signed-by=/etc/apt/keyrings/grafana.asc] https://apt.grafana.com stable main" >"$WORK/grafana.list"
  place "$WORK/grafana.list" /etc/apt/sources.list.d/grafana.list
  apt_update
  install -d -m 0755 "$LIB"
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
  for f in $FILES; do
    install -D -o root -g root -m "$(mode_of "$f")" "$HERE/files/$f" "/$f"
  done
  install -d -m 0755 /etc/qdb-observability /etc/qdb-observability/alloy.d
}

# Only the shared library is taken from the package: not the static library,
# not the headers, and nothing is registered with dpkg. A pipeline has the
# status of its last command, so a failed dpkg-deb leaves a file behind.
download_qdb_api() {
  arch=$(dpkg --print-architecture)
  download "$QDB_DOWNLOAD_BASE/${QDB_VERSION%.*}/$QDB_VERSION/api/c/qdb-api_$QDB_VERSION.$arch.deb" "$WORK/qdb-api.deb"
  { dpkg-deb --fsys-tarfile "$WORK/qdb-api.deb" || touch "$WORK/unpack-failed"; } |
    tar -x -C "$WORK" --wildcards '*/libqdb_api-*.so'
  [ ! -e "$WORK/unpack-failed" ] || die "cannot unpack the QuasarDB C API package"
  mv "$WORK/usr/lib/libqdb_api-$QDB_VERSION.so" "$WORK/libqdb_api.so"
}

create_collector_user() {
  getent passwd "$COLLECTOR_USER" >/dev/null ||
    adduser --system --group --no-create-home --home /nonexistent --shell /usr/sbin/nologin "$COLLECTOR_USER"
}

enable_units() {
  systemctl daemon-reload
  systemctl enable qdb-observability-node.service qdb-stats-collector.service alloy.service \
    qdb-observability-push-credential.timer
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

[ -z "$QDB_VERSION" ] || echo "$QDB_VERSION" | grep -Eq '^[0-9]+[.][0-9]+[.][0-9]+$' ||
  die "bad --qdb-version: $QDB_VERSION"
check_host
check_files
refuse_foreign_alloy
refuse_foreign_account

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
# A POSIX shell need not run the EXIT trap when a signal ends it.
trap 'exit 1' HUP INT TERM

# Everything is downloaded before Alloy or a file of this component changes.
install_prerequisites
download_alloy_key
[ -z "$QDB_VERSION" ] || download_qdb_api

install_alloy
install_files
[ -z "$QDB_VERSION" ] || place "$WORK/libqdb_api.so" "$LIB/libqdb_api.so"
create_collector_user
enable_units

echo "install.sh: done. Settings go in /etc/qdb-observability/node.env"
