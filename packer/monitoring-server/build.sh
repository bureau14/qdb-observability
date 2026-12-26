#!/bin/bash
# build.sh [--parameter NAME | --no-parameter] [PACKER BUILD OPTION...]
# Builds the image of the monitoring server and records its id in the SSM
# parameter /qdb/observability/server/ami-id of the same account and region,
# so that the last image can be found without a note of its id.
#
#   --parameter NAME  records the id in the parameter NAME instead
#   --no-parameter    records the id nowhere
#
# The region comes from AWS_REGION or AWS_DEFAULT_REGION, and the credentials
# from the environment too. All other options go to "packer build" unchanged.
# The other values can also be in local.auto.pkrvars.hcl beside this file.
#
# Standard output gets the image id and nothing else; the progress goes to
# standard error. Older images stay.

set -euo pipefail

DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
PARAMETER=/qdb/observability/server/ami-id
REGION=${AWS_REGION:-${AWS_DEFAULT_REGION:-}}

# Every run has a manifest of its own, so that two builds in one checkout
# cannot take each other's image.
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
MANIFEST=$WORK_DIR/packer-manifest.json

fail() {
  echo "build.sh: $*" >&2
  exit 1
}

# The commit of this checkout, with "-dirty" behind it when a file under the
# directories that the image is built from differs from it.
source_commit() {
  commit=$(git -C "$DIR" rev-parse HEAD) || return 1
  changes=$(git -C "$DIR" status --porcelain --untracked-files=all -- . ../common ../../node) || return 1
  printf '%s%s\n' "$commit" "${changes:+-dirty}"
}

# Packer uploads the whole of files/ and node/, also what git ignores and a
# plain "git status" does not show, such as a key.
ignored_upload_files() {
  git -C "$DIR" status --porcelain --untracked-files=all --ignored -- files ../../node |
    sed -n 's/^!! //p'
}

# build_image COMMIT [PACKER BUILD OPTION...]
# Of two values for one variable Packer takes the last, so an option cannot
# send the image to another region than the parameter.
build_image() {
  commit=$1
  shift
  packer init "$DIR" >&2
  packer build "$@" -var "region=$REGION" -var "git_commit=$commit" \
    -var "manifest_path=$MANIFEST" "$DIR" >&2
}

# The manifest names the image as <region>:<image id>. Anything else than one
# image fails here, before it is written to the parameter.
image_from_manifest() {
  python3 -I -c '
import json, re, sys
[build] = json.load(open(sys.argv[1]))["builds"]
print(re.fullmatch("[^:]+:(ami-(?:[0-9a-f]{8}|[0-9a-f]{17}))", build["artifact_id"])[1])
' "$MANIFEST"
}

stored_image() {
  aws ssm get-parameter --region "$REGION" --name "$PARAMETER" \
    --query Parameter.Value --output text
}

# publish_image IMAGE_ID
# For this data type AWS checks that the image exists, but only after the
# call has returned, and drops a value that it refuses without an error. So
# what counts is the value that is read back. The check can take minutes.
publish_image() {
  aws ssm put-parameter --region "$REGION" --name "$PARAMETER" --type String \
    --data-type aws:ec2:image --value "$1" --overwrite >/dev/null ||
    fail "the image $1 is built, but its id cannot be written to $PARAMETER"
  echo "build.sh: waiting up to 5 minutes until $PARAMETER holds $1" >&2
  for _ in $(seq 60); do
    # On a first build the parameter does not exist until AWS has checked it.
    stored=$(stored_image 2>"$WORK_DIR/read-error") || stored=
    [ "$stored" != "$1" ] || return 0
    sleep 5
  done
  # Why the last read failed, if it did.
  cat "$WORK_DIR/read-error" >&2
  fail "the image $1 is built, but it is not confirmed that $PARAMETER holds its id.
The last read gave: ${stored:-no value}. The parameter can still change. Read it again later with
  aws ssm get-parameter --region $REGION --name $PARAMETER --query Parameter.Value --output text"
}

case "${1:-}" in
  --parameter)
    # A wrong name would otherwise show only after the build.
    [[ ${2:-} =~ ^/[a-zA-Z0-9_./-]+$ ]] ||
      fail "--parameter needs a name that starts with / and holds letters, digits and _ . / - only"
    PARAMETER=$2
    shift 2
    ;;
  --no-parameter)
    PARAMETER=
    shift
    ;;
esac

[ -n "$REGION" ] || fail "set AWS_REGION to the region to build in"
commit=$(source_commit) || fail "cannot tell the commit; build from a git clone of the repository"
ignored=$(ignored_upload_files) || fail "cannot list the files that git ignores"
[ -z "$ignored" ] || fail "git ignores these files, but they would go into the image; delete or move them:
$ignored"
build_image "$commit" "$@"
image=$(image_from_manifest) || fail "cannot read the image id from the manifest of Packer; the output of Packer above names the image"
[ -z "$PARAMETER" ] || publish_image "$image"
echo "$image"
