#!/bin/sh
# Builds a project's Docker image. Projects do not run this file directly: their
# docker/bin/build.sh downloads it and runs it. See docs/build-script.md.
#
# It asks for the environment first:
#   local       builds into your own Docker and pushes nothing
#   staging     builds the current commit and pushes it as staging-<commit>
#   production  copies the image tested on staging and gives it a version
#
# Registries and image names are remembered per environment in
# docker/bin/.build.env.

if [ -z "${BUILD_PROJECT_DIR:-}" ] || [ -z "${BUILD_IMAGE_NAME:-}" ]; then
    echo "Run this through docker/bin/build.sh in your project." >&2
    exit 1
fi
cd "$BUILD_PROJECT_DIR" || exit 1
SETTINGS_FILE="$BUILD_PROJECT_DIR/docker/bin/.build.env"

die() {
    printf '%s\n' "$1" >&2
    exit 1
}

# --- questions ---------------------------------------------------------------

# Reads one line into $LINE.
read_line() {
    LINE=""
    if ! read -r LINE && [ -z "$LINE" ]; then
        echo >&2
        die "Aborted: no input."
    fi
}

# ask_yes_no <question> <Y|N>: the second argument is what Enter means.
ask_yes_no() {
    if [ "$2" = Y ]; then hint="[Y/n]"; else hint="[y/N]"; fi
    while :; do
        printf '%s %s ' "$1" "$hint"
        read_line
        case "${LINE:-$2}" in
            y | Y | yes | YES) return 0 ;;
            n | N | no | NO) return 1 ;;
            *) echo "Please answer y or n." >&2 ;;
        esac
    done
}

# ask_value <label> <default>: confirms the default or asks for a value. The
# result is in $ANSWER.
ask_value() {
    if [ -n "$2" ] && ask_yes_no "$1: $2. Correct?" Y; then
        ANSWER=$2
        return
    fi
    while :; do
        printf '%s: ' "$1"
        read_line
        [ -z "$LINE" ] || break
        echo "A value is required." >&2
    done
    ANSWER=$LINE
}

# Removes what people paste along with a registry address.
clean_registry() {
    printf '%s\n' "$1" | sed -e 's#^https\{0,1\}://##' -e 's#/*$##'
}

# --- settings ----------------------------------------------------------------

# Reads KEY=value lines. The file is never run as a script.
load_settings() {
    STAGING_REGISTRY="" STAGING_REPOSITORY=""
    PRODUCTION_REGISTRY="" PRODUCTION_REPOSITORY=""
    LOCAL_REPOSITORY=""
    old_registry="" old_repository=""
    if [ -f "$SETTINGS_FILE" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            value=${line#*=}
            case "$line" in
                STAGING_REGISTRY=*) STAGING_REGISTRY=$value ;;
                STAGING_REPOSITORY=*) STAGING_REPOSITORY=$value ;;
                PRODUCTION_REGISTRY=*) PRODUCTION_REGISTRY=$value ;;
                PRODUCTION_REPOSITORY=*) PRODUCTION_REPOSITORY=$value ;;
                LOCAL_REPOSITORY=*) LOCAL_REPOSITORY=$value ;;
                REGISTRY=*) old_registry=$value ;;
                REPOSITORY=*) old_repository=$value ;;
            esac
        done < "$SETTINGS_FILE"
    fi
    # Older scripts knew one registry, which served production.
    PRODUCTION_REGISTRY=${PRODUCTION_REGISTRY:-$old_registry}
    PRODUCTION_REPOSITORY=${PRODUCTION_REPOSITORY:-$old_repository}
}

save_settings() {
    {
        printf 'STAGING_REGISTRY=%s\n' "$STAGING_REGISTRY"
        printf 'STAGING_REPOSITORY=%s\n' "$STAGING_REPOSITORY"
        printf 'PRODUCTION_REGISTRY=%s\n' "$PRODUCTION_REGISTRY"
        printf 'PRODUCTION_REPOSITORY=%s\n' "$PRODUCTION_REPOSITORY"
        printf 'LOCAL_REPOSITORY=%s\n' "$LOCAL_REPOSITORY"
    } > "$SETTINGS_FILE" || die "Could not save $SETTINGS_FILE."
}

# --- git and registry --------------------------------------------------------

fetch_git() {
    git fetch --quiet --tags origin 2> /dev/null ||
        echo "Warning: could not reach GitHub; using the branches and tags known here." >&2
}

# Stops unless every file is committed, so an image always matches its commit.
require_clean() {
    changes=$(git status --porcelain) || die "$BUILD_PROJECT_DIR is not a usable git project."
    [ -z "$changes" ] || die "These files are not committed:
$changes
Commit, ignore or remove them, then try again."
}

# lookup_image <ref>: puts its digest in $DIGEST, or nothing if there is no such
# image. Any other error stops the script: a registry that cannot be read must
# not look like one without the image.
lookup_image() {
    if DIGEST=$(docker buildx imagetools inspect "$1" --format '{{.Manifest.Digest}}' 2>&1 < /dev/null); then
        [ -n "$DIGEST" ] || die "Docker did not report a digest for $1."
        return
    fi
    case "$DIGEST" in
        *"$1: not found"*) DIGEST="" ;;
        *) die "Could not check $1:
$DIGEST
If this is a login problem, run: docker login ${1%%/*}" ;;
    esac
}

staging_tag() { # <commit>
    printf 'staging-%.12s\n' "$1"
}

# --- environments ------------------------------------------------------------

# build_image <ref> <--push|--load>
build_image() {
    docker buildx build --platform linux/amd64 --tag "$1" "$2" . ||
        die "The build of $1 failed."
}

run_local() {
    ask_value "Image name" "${LOCAL_REPOSITORY:-$BUILD_IMAGE_NAME}"
    LOCAL_REPOSITORY=$ANSWER
    save_settings

    build_image "$LOCAL_REPOSITORY:local" --load
    echo "Built $LOCAL_REPOSITORY:local. Nothing was pushed."
}

run_staging() {
    ask_value "Registry" "$STAGING_REGISTRY"
    STAGING_REGISTRY=$(clean_registry "$ANSWER")
    save_settings
    ask_value "Image name" "${STAGING_REPOSITORY:-$BUILD_IMAGE_NAME}"
    STAGING_REPOSITORY=$ANSWER
    save_settings

    fetch_git
    require_clean
    commit=$(git rev-parse HEAD) || die "This project has no commits yet."
    [ -n "$(git branch -r --contains "$commit")" ] ||
        die "This commit is not on GitHub yet, so nobody else could find its code. Run git push, then try again."

    tag=$(staging_tag "$commit")
    image="$STAGING_REGISTRY/$STAGING_REPOSITORY:$tag"
    lookup_image "$image"
    if [ -n "$DIGEST" ]; then
        echo "$image is already there. Nothing to build."
        echo "Digest: $DIGEST"
        return
    fi

    branch=$(git symbolic-ref --quiet --short HEAD) || branch=commit
    echo "Building $branch at ${tag#staging-} as $tag"
    build_image "$image" --push
    lookup_image "$image"
    [ -n "$DIGEST" ] || die "$image was pushed, but the registry does not have it."
    echo "Pushed $image"
    echo "Digest: $DIGEST"
}

run_production() {
    echo "Not available yet." >&2
    return 1
}

load_settings
while :; do
    printf 'Environment (local / staging / production): '
    read_line
    case "$LINE" in
        local) run_local; exit ;;
        staging) run_staging; exit ;;
        production) run_production; exit ;;
        *) echo "Please type local, staging or production." >&2 ;;
    esac
done
# end of shared build script
