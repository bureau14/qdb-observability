#!/bin/bash
# build.sh [PACKER BUILD OPTION...]
# Builds the image of the monitoring server and records its id in the SSM
# parameter /qdb/observability/server/ami-id of the same account and region,
# so that the last image can be found without a note of its id.
#
# The region comes from AWS_REGION or AWS_DEFAULT_REGION, and the credentials
# from the environment too. The options go to "packer build" unchanged. The
# other values can also be in local.auto.pkrvars.hcl beside this file.
#
# Standard output gets the image id and nothing else; the progress goes to
# standard error. Older images stay.

set -euo pipefail

DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
MANIFEST=$DIR/packer-manifest.json
PARAMETER=/qdb/observability/server/ami-id
REGION=${AWS_REGION:-${AWS_DEFAULT_REGION:-}}

fail() {
  echo "build.sh: $*" >&2
  exit 1
}

# The commit of this checkout, with "-dirty" behind it when a file that goes
# into the image was changed or added since. Packer uploads the whole of files/
# and node/, so there a file that git ignores counts too, such as a key.
source_commit() {
  commit=$(git -C "$DIR" rev-parse HEAD) || return 1
  changes=$(
    git -C "$DIR" status --porcelain --untracked-files=all -- . ../common ../../node &&
      git -C "$DIR" status --porcelain --untracked-files=all --ignored -- files ../../node
  ) || return 1
  printf '%s%s\n' "$commit" "${changes:+-dirty}"
}

# build_image COMMIT [PACKER BUILD OPTION...]
# Packer adds to a manifest that exists, and leaves it alone when a build
# fails. Without the old one, the id in it can only be that of this build.
# Of two values for one variable Packer takes the last, so an option cannot
# send the image to another region than the parameter.
build_image() {
  commit=$1
  shift
  rm -f "$MANIFEST"
  packer init "$DIR" >&2
  packer build "$@" -var "region=$REGION" -var "git_commit=$commit" "$DIR" >&2
}

# The manifest names the image as <region>:<image id>.
image_from_manifest() {
  python3 -I -c '
import json, sys
print(json.load(open(sys.argv[1]))["builds"][-1]["artifact_id"].split(":")[1])
' "$MANIFEST"
}

stored_image() {
  aws ssm get-parameter --region "$REGION" --name "$PARAMETER" \
    --query Parameter.Value --output text
}

# publish_image IMAGE_ID
# For this data type AWS checks that the image exists, but only after the
# call has returned, and drops a value that it refuses without an error. So
# what counts is the value that is read back.
publish_image() {
  aws ssm put-parameter --region "$REGION" --name "$PARAMETER" --type String \
    --data-type aws:ec2:image --value "$1" --overwrite >/dev/null ||
    fail "the image $1 is built, but its id cannot be written to $PARAMETER"
  for _ in $(seq 30); do
    # On a first build the parameter does not exist until AWS has checked it.
    if [ "$(stored_image 2>/dev/null)" = "$1" ]; then
      return 0
    fi
    sleep 2
  done
  # Shows the value that is there instead, or why it cannot be read.
  stored_image >&2 || true
  fail "the image $1 is built, but $PARAMETER does not hold its id after a minute"
}

[ -n "$REGION" ] || fail "set AWS_REGION to the region to build in"
commit=$(source_commit) || fail "cannot tell the commit; build from a git clone of the repository"
build_image "$commit" "$@"
image=$(image_from_manifest) || fail "cannot read the image id from $MANIFEST"
publish_image "$image"
echo "$image"
