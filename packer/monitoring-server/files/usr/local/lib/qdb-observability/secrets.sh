#!/bin/sh
# Functions for the settings and the Secrets Manager secrets of the monitoring
# server. Not a command: a script sources this file. The script runs as root
# and makes /run/qdb-observability before it uses a secret.
#
# Several units can use these functions at the same time, so every temporary
# file has a name of its own. The functions that work with secrets have a
# subshell as their body: their variables cannot overwrite those of a caller,
# and each removes its own temporary file, also when a signal ends it.

SETTINGS=/etc/qdb-observability/server.env

# --- messages and settings -------------------------------------------------------

warn() {
  echo "${0##*/}: $*" >&2
}

die() {
  warn "$@"
  exit 1
}

# setting NAME DEFAULT
# The value of the last NAME=value line. The file is read and never sourced,
# so a value cannot run code. A file that cannot be read is an error, and
# not the default.
setting() {
  v=$(awk -v name="$1=" 'index($0, name) == 1 { v = substr($0, length(name) + 1) } END { print v }' "$SETTINGS") ||
    die "cannot read $SETTINGS"
  printf '%s' "${v:-$2}"
}

# region_of ARN
# Prints nothing for a value without a colon, such as the name of a secret.
region_of() {
  printf '%s' "$1" | cut -s -d: -f4
}

# --- calls to Secrets Manager ----------------------------------------------------

# Prints the name of a new, empty file that only root can read. /run is in
# memory, so a secret value in it never reaches a disk.
temporary_file() {
  mktemp /run/qdb-observability/secret.XXXXXX
}

# secrets_manager ARGUMENTS...
# One bounded try: without the limits a route that drops packets holds a
# call for minutes.
secrets_manager() {
  AWS_MAX_ATTEMPTS=1 aws secretsmanager "$@" --cli-connect-timeout 5 --cli-read-timeout 10
}

# reason_of_failure FILE
# Names what went wrong in the error output of the AWS CLI. The journal goes
# to Loki, where everybody who can sign in to Grafana can read it, so the
# output itself is never logged.
reason_of_failure() {
  code=$(sed -n 's/.*An error occurred (\([A-Za-z0-9.]*\)).*/\1/p' "$1" | head -n 1)
  if [ -n "$code" ]; then
    echo "$code"
  elif grep -qi 'credentials' "$1"; then
    echo "no credentials of the instance role"
  elif grep -qi -e 'could not connect' -e 'timeout' -e 'timed out' "$1"; then
    echo "no connection to Secrets Manager"
  else
    echo "unknown error; run the command by hand to see it"
  fi
}

# read_secret SECRET_ID [STAGE]
# Prints the secret value, of the current version unless STAGE names another
# one. Exit status 1 means the secret has no such value yet, and 2 means the
# call failed for another reason. A secret that does not exist gives the same
# error code as one without a value, and only the text tells them apart.
read_secret() (
  e=$(temporary_file) || exit 2
  trap 'rm -f "$e"' EXIT
  trap 'exit 2' HUP INT TERM
  if out=$(secrets_manager get-secret-value --region "$(region_of "$1")" --secret-id "$1" \
    ${2:+--version-stage "$2"} --query SecretString --output text 2>"$e"); then
    printf '%s' "$out"
  elif grep -q 'ResourceNotFoundException.*secret value' "$e"; then
    exit 1
  else
    warn "cannot read the secret: $(reason_of_failure "$e")"
    exit 2
  fi
)

# write_secret SECRET_ID FILE [VERSION_ID]
# Puts the content of FILE into the secret as a new version. The value comes
# from a file, so that it is not on a command line. FILE is an absolute path.
write_secret() (
  e=$(temporary_file) || exit 1
  trap 'rm -f "$e"' EXIT
  trap 'exit 1' HUP INT TERM
  secrets_manager put-secret-value --region "$(region_of "$1")" --secret-id "$1" \
    ${3:+--client-request-token "$3"} --secret-string "file://$2" >/dev/null 2>"$e" || {
    warn "cannot write the secret: $(reason_of_failure "$e")"
    exit 1
  }
)

# --- secrets that the server fills itself ----------------------------------------

# first_version_id SECRET_ID
# The same for every writer of this secret. Secrets Manager refuses a second
# value under one id: of two servers that start at the same time only one can
# write the first value.
first_version_id() {
  printf '%s' "$1" | sha256sum | cut -c 1-64
}

# fill_secret SECRET_ID GENERATOR
# Prints the secret value. When the secret is empty, it first gets what the
# command GENERATOR prints. What counts is always the value that is read back
# and never the one that was written: another server can have been first.
# GENERATOR runs in a subshell of its own, so its variables and an exit in it
# do not reach this function. It must return its own failures, because set -e
# has no effect in it.
fill_secret() (
  rc=0
  value=$(read_secret "$1") || rc=$?
  if [ "$rc" -eq 1 ]; then
    # Without its id the write would succeed also when another server was first.
    id=$(first_version_id "$1")
    if [ "${#id}" -ne 64 ]; then
      warn "cannot compute the version id of the first value"
      exit 1
    fi
    f=$(temporary_file) || exit 1
    trap 'rm -f "$f"' EXIT
    trap 'exit 1' HUP INT TERM
    ("$2") >"$f" || exit 1
    write_secret "$1" "$f" "$id" || true
    rc=0
    value=$(read_secret "$1") || rc=$?
  fi
  [ "$rc" -eq 0 ] || exit 1
  printf '%s' "$value"
)

# try_for SECONDS COMMAND...
# Runs the command until it succeeds, for about SECONDS, and prints what the
# successful run printed. The instance role can take a moment to become usable
# on a first boot.
try_for() (
  deadline=$(($(date +%s) + $1))
  shift
  until out=$("$@"); do
    [ "$(date +%s)" -lt "$deadline" ] || exit 1
    sleep 5
  done
  printf '%s' "$out"
)
