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
    message=$(git fetch --tags origin 2>&1) ||
        echo "Warning: git fetch failed; using the branches and tags known here.
$message" >&2
}

# Stops unless every file is committed, so an image always matches its commit.
require_clean() {
    changes=$(git status --porcelain --untracked-files=normal) || die "$BUILD_PROJECT_DIR is not a usable git project."
    [ -z "$changes" ] || die "These files are not committed:
$changes
Commit, ignore or remove them, then try again."
}

require_pushed() { # <commit>
    [ -n "$(git branch -r --contains "$1")" ] ||
        die "This commit is not on GitHub yet, so nobody else could find its code. Run git push, then try again."
}

# lookup_image <ref>: puts its digest in $DIGEST, or nothing if there is no such
# image. Any other error stops the script: a registry that cannot be read must
# not look like one without the image.
lookup_image() {
    if DIGEST=$(docker buildx imagetools inspect "$1" --format '{{.Manifest.Digest}}' 2> "$ERRORS" < /dev/null); then
        [ -n "$DIGEST" ] || die "Docker did not report a digest for $1."
        return
    fi
    DIGEST=""
    message=$(cat "$ERRORS")
    case "$message" in
        *"$1: not found"*) ;;
        *) die "Could not check $1:
$message
If this is a login problem, run: docker login ${1%%/*}" ;;
    esac
}

staging_tag() { # <commit>
    printf 'staging-%.12s\n' "$1"
}

# --- versions ----------------------------------------------------------------

# The highest vX.Y.Z tag. Others, such as v1 or v1.2.3-rc1, do not count.
latest_version() {
    git tag --list --sort=-v:refname |
        grep -E '^v(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2}$' | sed -n 1p
}

# Puts the chosen version in $VERSION, without the v.
ask_version() {
    latest=$(latest_version)
    [ -n "$latest" ] || die "This project has no versions yet. Merge a pull request with a release label into main first."
    if ask_yes_no "Latest version: $latest. Use it?" Y; then
        VERSION=${latest#v}
        return
    fi
    while :; do
        printf 'Version: '
        read_line
        VERSION=${LINE#v}
        ! printf '%s\n' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || break
        echo "Invalid version: $LINE. Use a version such as 1.5.0." >&2
    done
    git rev-parse --quiet --verify "refs/tags/v$VERSION" > /dev/null ||
        die "There is no version v$VERSION. Versions are git tags, made when a pull request is merged into main."
}

# A version tag can be old, moved or never pushed on this computer. Stops unless it
# is the same as on GitHub. Without a connection, the tag here has to do.
require_same_tag() {
    remote=$(git ls-remote --tags origin "refs/tags/v$VERSION" 2> /dev/null) || return 0
    [ -n "$remote" ] ||
        die "The tag v$VERSION is not on GitHub. If it was removed there, run git tag -d v$VERSION. If you made it, push it."
    [ "$(printf '%s\n' "$remote" | awk '{ print $1 }')" = "$(git rev-parse "refs/tags/v$VERSION")" ] ||
        die "The tag v$VERSION is not the same as on GitHub. To use the one there, run:
  git tag -d v$VERSION
  git fetch --tags origin"
}

# Finds the staging images built from the same files as v$VERSION. Merging into
# main makes a new commit, so the commits differ while the files do not.
# $TESTED_DIGEST is the newest one or empty, $ALL_TESTED has all of them.
find_tested() {
    TESTED_DIGEST="" ALL_TESTED=""
    [ -n "$STAGING_REGISTRY" ] || return 0
    tree=$(git rev-parse "v$VERSION^{tree}") || die "Could not read v$VERSION."
    commits=$(git log --all --format='%H %T' | awk -v tree="$tree" '$2 == tree { print $1 }')
    while read -r commit; do
        [ -n "$commit" ] || continue
        lookup_image "$STAGING_REGISTRY/$STAGING_REPOSITORY:$(staging_tag "$commit")"
        [ -n "$DIGEST" ] || continue
        TESTED_DIGEST=${TESTED_DIGEST:-$DIGEST}
        ALL_TESTED="$ALL_TESTED $DIGEST"
    done << COMMITS
$commits
COMMITS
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
    require_pushed "$commit"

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
    ask_value "Registry" "$PRODUCTION_REGISTRY"
    PRODUCTION_REGISTRY=$(clean_registry "$ANSWER")
    save_settings
    ask_value "Image name" "${PRODUCTION_REPOSITORY:-$BUILD_IMAGE_NAME}"
    PRODUCTION_REPOSITORY=$ANSWER
    save_settings

    if [ -z "$STAGING_REGISTRY" ]; then
        printf 'Staging registry (empty if there is no staging): '
        read_line
        STAGING_REGISTRY=$(clean_registry "$LINE")
        if [ -n "$STAGING_REGISTRY" ]; then
            save_settings
            ask_value "Staging image name" "${STAGING_REPOSITORY:-$BUILD_IMAGE_NAME}"
            STAGING_REPOSITORY=$ANSWER
            save_settings
        fi
    fi
    STAGING_REPOSITORY=${STAGING_REPOSITORY:-$BUILD_IMAGE_NAME}

    fetch_git
    ask_version
    require_same_tag
    find_tested
    image="$PRODUCTION_REGISTRY/$PRODUCTION_REPOSITORY:$VERSION"
    lookup_image "$image"

    if [ -n "$DIGEST" ]; then
        case "$ALL_TESTED " in
            *" $DIGEST "*)
                echo "$image is already there, and it is the image tested on staging."
                echo "Digest: $DIGEST"
                return ;;
        esac
        die "$image already exists, but it is not an image tested on staging. It was not changed.
Digest: $DIGEST
Release a new version instead."
    elif [ -n "$TESTED_DIGEST" ]; then
        copy_to_production
    else
        build_for_production
    fi
}

copy_to_production() {
    source="$STAGING_REGISTRY/$STAGING_REPOSITORY@$TESTED_DIGEST"
    echo "Copying $source"
    # Without --prefer-index=false, Docker may wrap the image and change its digest.
    docker buildx imagetools create --prefer-index=false -t "$image" "$source" ||
        die "Copying to $image failed."
    lookup_image "$image"
    [ "$DIGEST" = "$TESTED_DIGEST" ] || die "The copy differs from the tested image. Do not deploy $image.
Tested: $TESTED_DIGEST
Copied: ${DIGEST:-nothing}"
    echo "Copied $image"
    echo "Digest: $DIGEST"
}

build_for_production() {
    if [ -n "$STAGING_REGISTRY" ]; then
        echo "The code of v$VERSION was never on staging. To test it first:
  1. git switch --detach v$VERSION
  2. Run this again and choose staging.
  3. Check it there, then run this again and choose production." >&2
    fi
    ask_yes_no "Build $VERSION for production without testing it on staging?" N ||
        die "Nothing was built."

    [ "$(git rev-parse HEAD)" = "$(git rev-parse "v$VERSION^{commit}")" ] ||
        die "The current commit is not v$VERSION. Run git switch --detach v$VERSION, then try again."
    require_clean
    require_pushed HEAD
    build_image "$image" --push
    lookup_image "$image"
    [ -n "$DIGEST" ] || die "$image was pushed, but the registry does not have it."
    echo "Pushed $image"
    echo "Digest: $DIGEST"
}

ERRORS=$(mktemp) || die "Could not create a temporary file."
trap 'rm -f "$ERRORS"' EXIT
trap 'exit 1' HUP INT TERM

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
