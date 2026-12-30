#!/bin/bash
# Last step of the qdbd image build. The qdb-server package makes keys, users
# and a database of its own when it is installed. Every instance would share
# what is left of them, so the build fails when anything is.

set -euo pipefail

# QuasarDB's own files only: the system has other *.key files.
left_behind() {
  find / -xdev \( -name 'cluster_p*.key' -o -name '*_private.key' -o -name 'users.conf*' -o -name qdbd.conf \) -print
  find /etc/qdb -name '*.key*' -print
  find /var/lib/qdb /var/log/qdb -mindepth 1 -print
}

found=$(left_behind)
if [ -n "$found" ]; then
  echo "check-image.sh: the image still holds data of the build instance:" >&2
  echo "$found" >&2
  exit 1
fi
