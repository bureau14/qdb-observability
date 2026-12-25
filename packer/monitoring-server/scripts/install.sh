#!/bin/bash
# Installs the monitoring server: nginx, Prometheus, Mimir, Loki, Grafana, the
# node component for the server's own metrics and logs, and the files/ tree.
# Enables the services and starts none of them: they need the settings and
# the data volume that only a deployment provides.
#
# Environment: DEB_ARCH, GRAFANA_VERSION, MIMIR_VERSION, LOKI_VERSION,
# PROMETHEUS_VERSION, PROMETHEUS_SHA256, ALLOY_VERSION.

set -euo pipefail

: "${DEB_ARCH:?}" "${GRAFANA_VERSION:?}" "${MIMIR_VERSION:?}" "${LOKI_VERSION:?}"
: "${PROMETHEUS_VERSION:?}" "${PROMETHEUS_SHA256:?}" "${ALLOY_VERSION:?}"

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_SUSPEND=1

BUILD_DIR=/tmp/qdb-observability-build
LIB=usr/local/lib/qdb-observability
SHARE=usr/local/share/qdb-observability

install_packages() {
  # xfsprogs and nvme-cli: the data volume. awscli: the three secrets of the
  # server. nftables: the rule for the instance metadata service. nginx and
  # openssl: TLS and its certificate.
  apt-get install -y -q --no-install-recommends xfsprogs nvme-cli awscli python3 nftables nginx openssl
  # The nginx package starts nginx at once and at every boot. Here
  # qdb-observability-tls.service starts it, once there is a certificate.
  systemctl disable --now nginx.service
}

# Also adds the Grafana package repository, which install_grafana_and_stores
# takes its packages from.
install_node_component() {
  bash "$BUILD_DIR/node/install.sh" --alloy-version "$ALLOY_VERSION"
}

# make_store_user NAME
# The packages of the stores keep a user that exists. The one that the Loki
# package makes itself has no group of its own, and that of the Mimir package
# has a home directory, which nothing here uses.
make_store_user() {
  useradd --system --user-group --no-create-home --shell /usr/sbin/nologin "$1"
}

install_grafana_and_stores() {
  make_store_user mimir
  make_store_user loki
  apt-get install -y -q "grafana=$GRAFANA_VERSION" "mimir=$MIMIR_VERSION" "loki=$LOKI_VERSION"
  # Both packages start their service at once: Loki with storage under /tmp,
  # Mimir in the home directory that its user does not have, so it fails.
  systemctl stop mimir.service loki.service
  rm -rf /tmp/loki
}

install_prometheus() {
  n="prometheus-$PROMETHEUS_VERSION.linux-$DEB_ARCH"
  d=$(mktemp -d)
  curl -fsSL -o "$d/$n.tar.gz" \
    "https://github.com/prometheus/prometheus/releases/download/v$PROMETHEUS_VERSION/$n.tar.gz"
  echo "$PROMETHEUS_SHA256  $d/$n.tar.gz" | sha256sum --check --quiet
  tar -xzf "$d/$n.tar.gz" -C "$d"
  install -o root -g root -m 0755 "$d/$n/prometheus" "$d/$n/promtool" /usr/local/bin/
  rm -rf "$d"
  useradd --system --no-create-home --shell /usr/sbin/nologin prometheus
}

# install_file PATH
# PATH is relative to files/ and to the root of the target filesystem. A .sh
# file in LIB is sourced by the commands beside it and is no command itself.
install_file() {
  case "$1" in
    "$LIB"/*.sh) mode=0644 ;;
    "$LIB"/*) mode=0755 ;;
    *) mode=0644 ;;
  esac
  install -D -o root -g root -m "$mode" "$BUILD_DIR/files/$1" "/$1"
}

install_files() {
  (cd "$BUILD_DIR/files" && find . -type f | sed 's|^\./||') | while read -r f; do
    install_file "$f"
  done
  install -d -o root -g root -m 0755 /var/lib/observability
}

# The name of a device unit holds backslashes, which a checkout on Windows
# cannot store, so the drop-in gets its place here and not under files/.
install_device_timeout() {
  unit=$(systemd-escape --path --suffix=device /dev/disk/by-label/qdb-obs-data)
  install -D -o root -g root -m 0644 "$BUILD_DIR/files/$SHARE/systemd/data-volume-device.conf" \
    "/etc/systemd/system/$unit.d/qdb-observability.conf"
}

# With a rule that does not load, nginx and Alloy stay down. Better that the
# build fails.
check_metadata_rule() {
  nft --check --file "/$SHARE/nftables/instance-metadata.nft"
}

enable_services() {
  systemctl daemon-reload
  systemctl enable qdb-observability-metadata-access.service
  systemctl enable qdb-observability-server.service prometheus.service mimir.service loki.service grafana-server.service
  systemctl enable qdb-observability-tls.service qdb-observability-tls.timer
}

install_packages
install_node_component
install_grafana_and_stores
install_prometheus
install_files
install_device_timeout
check_metadata_rule
enable_services
