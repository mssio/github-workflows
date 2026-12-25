#!/bin/sh
# Builds this project's Docker image with the shared script from
# https://github.com/mssio/github-workflows (see docs/build-script.md there).
#
# Usage: docker/bin/build.sh

IMAGE_NAME="my-app"
# v1 gets fixes automatically. Use an exact version such as v1.2.0, or a full
# commit, to decide yourself when to update.
SCRIPT_VERSION="v1"

# An empty CDPATH keeps cd from printing the folder too.
BIN_DIR=$(CDPATH="" cd -- "$(dirname "$0")" && pwd) || exit 1
SAVED="$BIN_DIR/.build-script-$SCRIPT_VERSION.sh"
DOWNLOAD="$SAVED.$$"
trap 'rm -f "$DOWNLOAD"' EXIT
trap 'exit 1' HUP INT TERM

echo "Using build script $SCRIPT_VERSION"
# The last line shows that the download is complete.
if curl --fail --silent --show-error --location --proto '=https' \
    --connect-timeout 5 --max-time 30 --output "$DOWNLOAD" \
    "https://raw.githubusercontent.com/mssio/github-workflows/$SCRIPT_VERSION/docker/build.sh" &&
    [ "$(tail -n 1 "$DOWNLOAD")" = "# end of shared build script" ]; then
    mv "$DOWNLOAD" "$SAVED" || exit 1
elif [ -f "$SAVED" ]; then
    echo "Warning: could not download the build script; using the saved copy." >&2
else
    echo "Could not download build script $SCRIPT_VERSION, and there is no saved copy." >&2
    exit 1
fi

BUILD_PROJECT_DIR=$(cd "$BIN_DIR/../.." && pwd) || exit 1
BUILD_IMAGE_NAME=$IMAGE_NAME
export BUILD_PROJECT_DIR BUILD_IMAGE_NAME
rm -f "$DOWNLOAD"
exec sh "$SAVED"
