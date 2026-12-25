#!/usr/bin/env bash
# Runs docker/build.sh and its wrapper against throwaway git repos, with a fake
# `docker` and `curl`. Nothing is built, pushed or downloaded.
#
# Usage: bash tests/build.sh [local|staging|production|wrapper]...
# With no names it runs every part. Parts are independent, so they can run at
# the same time in separate processes.
# BUILD_SH picks the shell that runs the scripts, such as BUILD_SH=dash.

# `$(...)` in single quotes is text to compare, not shell.
# shellcheck disable=SC2016

set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/docker/build.sh
BUILD_SH=${BUILD_SH:-sh}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
passed=0 failed=0 projects=0

# Keep the developer's own git settings out of the tests.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_COMMITTER_DATE='2026-01-01T00:00:00Z' GIT_AUTHOR_DATE='2026-01-01T00:00:00Z'

mkdir "$TMP/bin"
# Pushed images are "<ref> <digest>" lines in $IMAGES.
cat > "$TMP/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
echo "$*" >> "$DOCKER_LOG"
digest_of() { awk -v ref="$1" '$1 == ref { digest = $2 } END { print digest }' "$IMAGES"; }
case "${1:-} ${2:-} ${3:-}" in
  'buildx build '*)
    [ "${BUILD_FAIL:-}" != 1 ] || { echo 'ERROR: build failed' >&2; exit 1; }
    while [ $# -gt 0 ]; do
      case $1 in
        --tag) ref=$2 ;;
        --push) echo "$ref sha256:built" >> "$IMAGES" ;;
      esac
      shift
    done ;;
  'buildx imagetools inspect')
    [ "${5:-} ${6:-}" = '--format {{.Manifest.Digest}}' ] ||
      { echo "fake docker: wrong options: $*" >&2; exit 2; }
    [ -z "${INSPECT_ERROR:-}" ] || { echo "ERROR: $INSPECT_ERROR" >&2; exit 1; }
    [ -z "${INSPECT_WARNING:-}" ] || echo "$INSPECT_WARNING" >&2
    digest=$(digest_of "$4")
    [ -n "$digest" ] || { echo "ERROR: $4: not found" >&2; exit 1; }
    echo "$digest" ;;
  'buildx imagetools create')
    shift 3
    exact=no
    [ "$1" != --prefer-index=false ] || { exact=yes; shift; }
    [ "$1" = -t ] || { echo "fake docker: wrong options: $*" >&2; exit 2; }
    grep -qE "^${3%@*}:[^ ]+ ${3#*@}$" "$IMAGES" || { echo "ERROR: $3: not found" >&2; exit 1; }
    digest=${COPY_DIGEST:-${3#*@}}
    [ $exact = yes ] || digest=sha256:changed
    echo "$2 $digest" >> "$IMAGES" ;;
  *) echo "fake docker: unexpected: $*" >&2; exit 2 ;;
esac
DOCKER
chmod +x "$TMP/bin/docker"
export PATH="$TMP/bin:$PATH"

parts=" ${*:-local staging production wrapper} "
for part in $parts; do
  case $part in
    local | staging | production | wrapper) ;;
    *) echo "unknown part: $part" >&2; exit 2 ;;
  esac
done
part() { [[ $parts == *" $1 "* ]]; }

# --- helpers -----------------------------------------------------------------

check() { # <name> <command...>
  local name=$1
  shift
  if "$@"; then
    passed=$((passed + 1))
    echo "ok   $name"
  else
    failed=$((failed + 1))
    echo "FAIL $name"
  fi
}

same() { # <actual> <expected>
  [ "$1" = "$2" ] || { printf '     got:  %s\n     want: %s\n' "$1" "$2"; return 1; }
}

has() { # <text> <part>
  [[ $1 == *"$2"* ]] || { printf '     got:  %s\n     want part: %s\n' "$1" "$2"; return 1; }
}

lacks() { # <text> <part>
  [[ $1 != *"$2"* ]] || { printf '     got:  %s\n     want none of: %s\n' "$1" "$2"; return 1; }
}

has_line() { # <text> <line>
  has $'\n'"$1"$'\n' $'\n'"$2"$'\n'
}

new_project() { # a pushed project at $P, on main
  projects=$((projects + 1))
  P="$TMP/my project $projects"
  ORIGIN=$TMP/origin$projects
  export DOCKER_LOG=$TMP/docker$projects.log IMAGES=$TMP/images$projects
  : > "$DOCKER_LOG"
  : > "$IMAGES"
  git init -q --bare -b main "$ORIGIN"
  git init -q -b main "$P"
  g config user.name Tester
  g config user.email tester@example.com
  g remote add origin "$ORIGIN"
  mkdir -p "$P/docker/bin"
  : > "$P/Dockerfile"
  printf '%s\n' 'docker/bin/.build.env' 'docker/bin/.build-script-*' > "$P/.gitignore"
  g add .
  g commit -qm first
  g push -q origin main
}

g() { git -C "$P" "$@"; }

run() { # <input line...>
  local input=
  [ $# -eq 0 ] || input=$(printf '%s\n' "$@"; echo .)
  run_raw "${input%.}" "$BUILD_SH" "$SCRIPT"
}

run_raw() { # <input> <command...>: sets $status, $out and $err
  local input=$1
  shift
  mkdir -p "$TMP/elsewhere"
  out=$(cd "$TMP/elsewhere" && printf '%s' "$input" |
    BUILD_PROJECT_DIR=$P BUILD_IMAGE_NAME=${NAME-my-app} "$@" 2> "$TMP/err")
  status=$?
  err=$(cat "$TMP/err")
  log=$(cat "$DOCKER_LOG")
}

settings() { cat "$P/docker/bin/.build.env"; }
save() { printf '%s\n' "$@" > "$P/docker/bin/.build.env"; }

R=registry.example.com

commit() { # <file>: commits a new file and pushes the current branch
  echo "$1" > "$P/$1"
  g add "$1"
  g commit -qm "add $1"
  g push -q origin HEAD
}

short() { g rev-parse "${1:-HEAD}" | cut -c1-12; }
builds() { grep -c '^buildx build' <<< "$log"; }

# --- questions, settings and local builds ------------------------------------

if part local; then

new_project
run local ''
check 'local: succeeds' same "$status" 0
check 'local: builds and loads' same "$log" \
  'buildx build --platform linux/amd64 --tag my-app:local --load .'
check 'local: says nothing was pushed' has "$out" 'Built my-app:local. Nothing was pushed.'

new_project
echo 'FROM scratch' > "$P/Dockerfile"
run local ''
check 'local: allows uncommitted changes' same "$status" 0
check 'local: builds uncommitted changes' has "$log" '--tag my-app:local'

new_project
run local n other
check 'local: name is saved' has_line "$(settings)" LOCAL_REPOSITORY=other
run local ''
check 'local: name is remembered' has "${log##*$'\n'}" '--tag other:local'

new_project
others=(STAGING_REGISTRY=s.example.com STAGING_REPOSITORY=s
  PRODUCTION_REGISTRY=p.example.com PRODUCTION_REPOSITORY=p)
save "${others[@]}" LOCAL_REPOSITORY=l
run local n other
for line in "${others[@]}"; do
  check "local: keeps $line" has_line "$(settings)" "$line"
done

new_project
save REGISTRY=r.example.com REPOSITORY=old
run local ''
check 'settings: old registry becomes production' has_line "$(settings)" PRODUCTION_REGISTRY=r.example.com
check 'settings: old name becomes production' has_line "$(settings)" PRODUCTION_REPOSITORY=old
check 'settings: old registry key is gone' lacks $'\n'"$(settings)" $'\nREGISTRY='
check 'settings: old name key is gone' lacks $'\n'"$(settings)" $'\nREPOSITORY='

new_project
save PRODUCTION_REGISTRY=new.example.com REGISTRY=r.example.com
run local ''
check 'settings: new ones beat old ones' has_line "$(settings)" PRODUCTION_REGISTRY=new.example.com

new_project
BUILD_FAIL=1 run local ''
check 'local: failed build fails' same "$status" 1
check 'local: failed build is not reported as built' lacks "$out" Built

new_project
save 'LOCAL_REPOSITORY=$(touch hacked)'
run local n my-app
check 'settings: are not executed' same "$(find "$TMP" -name hacked)" ''
check 'settings: are shown as text' has "$out" '$(touch hacked)'

new_project
run '' prod local ''
check 'environment: asks until valid' same "$status" 0
check 'environment: has no default' same "$(grep -c 'local, staging or production' <<< "$err")" 2

new_project
run
check 'environment: end of input fails' same "$status" 1
check 'environment: end of input is explained' has "$err" 'Aborted: no input.'
check 'environment: end of input builds nothing' same "$log" ''

new_project
run local
check 'name: end of input fails' same "$status" 1
check 'name: end of input is explained' has "$err" 'Aborted: no input.'
check 'name: end of input builds nothing' same "$log" ''

new_project
run local maybe ''
check 'answers: asks again' has "$err" 'Please answer y or n.'
check 'answers: continues' has "$log" '--tag my-app:local'

clean_registry() {
  "$BUILD_SH" -c "$(sed -n '/^clean_registry()/,/^}/p' "$SCRIPT")"$'\nclean_registry "$1"' sh "$1"
}
check 'clean_registry: https and slashes' same "$(clean_registry https://r.example.com//)" r.example.com
check 'clean_registry: http' same "$(clean_registry http://r.example.com)" r.example.com
check 'clean_registry: keeps port and path' same \
  "$(clean_registry r.example.com:5000/team/)" r.example.com:5000/team

new_project
run_raw '' env BUILD_PROJECT_DIR= "$BUILD_SH" "$SCRIPT"
check 'wrapper only: fails without it' same "$status" 1
check 'wrapper only: says what to run' has "$err" docker/bin/build.sh

fi

# --- staging -----------------------------------------------------------------

if part staging; then

for branch in feature/x develop release/1.5.0 hotfix/x; do
  new_project
  g switch -qc "$branch"
  commit a
  run staging $R ''
  check "staging: $branch succeeds" same "$status" 0
  check "staging: builds $branch" has_line "$log" \
    "buildx build --platform linux/amd64 --tag $R/my-app:staging-$(short) --push ."
  check "staging: shows $branch" has "$out" "Building $branch at $(short) as staging-$(short)"
  check "staging: shows the digest for $branch" has "$out" 'Digest: sha256:built'
done

new_project
g switch -q --detach
run staging $R ''
check 'staging: detached HEAD succeeds' same "$status" 0
check 'staging: detached HEAD is shown' has "$out" "Building commit at $(short)"

new_project
run staging $R ''
commit a
run staging '' ''
check 'staging: registry is remembered' has_line "$(cat "$IMAGES")" "$R/my-app:staging-$(short) sha256:built"
check 'staging: production settings stay empty' has_line "$(settings)" PRODUCTION_REGISTRY=

new_project
run staging https://$R/ ''
check 'staging: cleans the registry' has_line "$(settings)" STAGING_REGISTRY=$R

new_project
echo changed > "$P/Dockerfile"
run staging $R ''
check 'staging: refuses changed files' same "$status $(builds)" '1 0'
check 'staging: names changed files' has "$err" Dockerfile

new_project
: > "$P/notes.txt"
run staging $R ''
check 'staging: refuses untracked files' same "$status $(builds)" '1 0'
check 'staging: names untracked files' has "$err" notes.txt

new_project
g config status.showUntrackedFiles no
: > "$P/notes.txt"
run staging $R ''
check 'staging: refuses untracked files that git status hides' same "$status $(builds)" '1 0'

new_project
echo '*.local' >> "$P/.gitignore"
g commit -qam ignore
g push -q origin main
: > "$P/a.local"
run staging $R ''
check 'staging: allows ignored files' same "$status $(builds)" '0 1'

new_project
g commit -q --allow-empty -m unpushed
run staging $R ''
check 'staging: refuses an unpushed commit' same "$status $(builds)" '1 0'
check 'staging: says to push it' has "$err" 'git push'

new_project
rm -rf "$P/.git"
run staging $R ''
check 'staging: refuses a folder without git' same "$status $(builds)" '1 0'

new_project
echo "$R/my-app:staging-$(short) sha256:old" > "$IMAGES"
run staging $R ''
check 'staging: does not rebuild an existing image' same "$status $(builds)" '0 0'
check 'staging: shows the existing digest' has "$out" sha256:old

new_project
echo "$R/my-app:staging-$(short) sha256:old" > "$IMAGES"
INSPECT_WARNING='WARNING: old config' run staging $R ''
check 'staging: a Docker warning is not part of the digest' has_line "$out" 'Digest: sha256:old'

new_project
INSPECT_ERROR='failed to authorize: 401 Unauthorized' run staging $R ''
check 'staging: login error stops' same "$status $(builds)" '1 0'
check 'staging: login error is shown' has "$err" 'failed to authorize: 401 Unauthorized'
check 'staging: login error says how to log in' has "$err" "docker login $R"

new_project
INSPECT_ERROR="dial tcp: lookup $R: no such host" run staging $R ''
check 'staging: network error stops' same "$status $(builds)" '1 0'

new_project
INSPECT_ERROR='unexpected status from GET request: 404 Not Found' run staging $R ''
check 'staging: a 404 that is not about the image stops' same "$status $(builds)" '1 0'

new_project
rm -rf "$ORIGIN"
run staging $R ''
check 'staging: works offline' same "$status $(builds)" '0 1'
check 'staging: offline warns' has "$err" 'git fetch failed'

new_project
BUILD_FAIL=1 run staging $R ''
check 'staging: failed build fails' same "$status" 1
check 'staging: failed build is not reported as pushed' lacks "$out" Pushed

new_project
run staging
check 'staging: end of input at registry' same "$status $log" '1 '
run staging $R
check 'staging: end of input at name' same "$status $log" '1 '

fi

# --- production --------------------------------------------------------------

if part production; then

S=staging.example.com

release() { # <branch> <version>: merges into main as GitHub does, and tags it
  g switch -q main
  g merge -q --no-ff -m "Merge $1" "$1"
  g tag "$2"
  g push -q origin main "$2"
}

staged() { # <commit> <digest>
  echo "$S/my-app:staging-$(short "$1") $2" >> "$IMAGES"
}

live() { echo "$R/my-app:$1 $2" >> "$IMAGES"; }

copies() { grep -c '^buildx imagetools create' <<< "$log"; }

result() { echo "$status $(copies) $(builds)"; } # <status> <copies> <builds>

new_release() { # [digest]: v1.5.0 from develop, staged with that digest
  new_project
  save STAGING_REGISTRY=$S STAGING_REPOSITORY=my-app \
    PRODUCTION_REGISTRY=$R PRODUCTION_REPOSITORY=my-app
  g switch -qc develop
  commit page
  [ "${1-sha256:tested}" = '' ] || staged HEAD "${1-sha256:tested}"
  release develop v1.5.0
}

pushed() { has_line "$(cat "$IMAGES")" "$1"; }

new_release
run production '' '' ''
check 'production: copies, does not build' same "$(result)" '0 1 0'
check 'production: copies by digest' has_line "$log" \
  "buildx imagetools create --prefer-index=false -t $R/my-app:1.5.0 $S/my-app@sha256:tested"
check 'production: keeps the digest' pushed "$R/my-app:1.5.0 sha256:tested"
check 'production: shows the digest' has "$out" 'Digest: sha256:tested'

new_release
echo changed > "$P/Dockerfile"
run production '' '' ''
check 'production: ignores local changes when copying' same "$(result)" '0 1 0'

new_release
g switch -qc feature/y
commit y
run production '' '' ''
check 'production: works from another branch' pushed "$R/my-app:1.5.0 sha256:tested"

new_release
g switch -qc hotfix/x
commit fix
staged HEAD sha256:fix
release hotfix/x v1.5.1
run production '' '' ''
check 'production: copies a hotfix' pushed "$R/my-app:1.5.1 sha256:fix"

new_project
save STAGING_REGISTRY=$S STAGING_REPOSITORY=my-app \
  PRODUCTION_REGISTRY=$R PRODUCTION_REPOSITORY=my-app
g switch -qc develop
commit page
staged HEAD sha256:older
GIT_COMMITTER_DATE='2026-01-02T00:00:00Z' release develop v1.5.0
staged HEAD sha256:newer
run production '' '' ''
check 'production: uses the newest match' pushed "$R/my-app:1.5.0 sha256:newer"
echo "$S/my-app:staging-$(short develop) sha256:older" > "$IMAGES"
staged HEAD sha256:newer
live 1.5.0 sha256:older
: > "$DOCKER_LOG"
run production '' '' ''
check 'production: already there from an older match' same "$(result)" '0 0 0'

new_release
live 1.5.0 sha256:tested
run production '' '' ''
check 'production: already there succeeds' same "$(result)" '0 0 0'
check 'production: already there is said' has "$out" already

new_release
live 1.5.0 sha256:other
run production '' '' ''
check 'production: never overwrites a different image' same "$(result)" '1 0 0'

new_release ''
live 1.5.0 sha256:other
run production '' '' '' y
check 'production: never overwrites without a tested image' same "$(result)" '1 0 0'

new_release
g switch -qc hotfix/x
commit fix
release hotfix/x v1.5.1
g switch -q develop
commit more
staged HEAD sha256:more
release develop v1.6.0
run production '' '' '' ''
check 'production: hotfix not merged back stops' same "$(result)" '1 0 0'
check 'production: hotfix not merged back is explained' has "$err" 'never on staging'

new_release ''
run production '' '' '' y
check 'production: fresh build after a yes' same "$(result)" '0 0 1'
check 'production: fresh build is pushed' has "$log" "--tag $R/my-app:1.5.0 --push"

new_release ''
g switch -q develop
run production '' '' '' y
check 'production: fresh build needs the right commit' same "$(result)" '1 0 0'
check 'production: fresh build says how to get it' has "$err" 'git switch --detach v1.5.0'

new_release ''
: > "$P/notes.txt"
run production '' '' '' y
check 'production: fresh build needs a clean project' same "$(result)" '1 0 0'
check 'production: fresh build names the file' has "$err" notes.txt

new_release ''
save PRODUCTION_REGISTRY=$R PRODUCTION_REPOSITORY=my-app
run production '' '' '' '' y
check 'production: without staging builds' same "$(result)" '0 0 1'
check 'production: without staging saves none' has_line "$(settings)" STAGING_REGISTRY=

new_release
save PRODUCTION_REGISTRY=$R PRODUCTION_REPOSITORY=my-app
run production '' '' https://$S/ '' ''
check 'production: asks for staging' same "$(result)" '0 1 0'
check 'production: saves staging' has_line "$(settings)" STAGING_REGISTRY=$S

new_release
COPY_DIGEST=sha256:bad run production '' '' ''
check 'production: changed digest fails' same "$status" 1
check 'production: changed digest shows the tested one' has "$err" sha256:tested
check 'production: changed digest shows the copied one' has "$err" sha256:bad
check 'production: changed digest warns' has "$err" 'Do not deploy'

new_release
for tag in v1 v1.9.0 v1.10.0 v2.0.0-rc1 v01.99.0; do g tag $tag; done
g push -q --tags origin
run production '' '' ''
check 'production: offers the highest version' has "$out" 'Latest version: v1.10.0. Use it?'
check 'production: copies the highest version' pushed "$R/my-app:1.10.0 sha256:tested"

new_release
run production '' '' n 1.5 latest v1.5.0
check 'production: typed version' pushed "$R/my-app:1.5.0 sha256:tested"
check 'production: rejects bad versions' same "$(grep -c 'Invalid version' <<< "$err")" 2

new_release
run production '' '' n 9.9.9 y
check 'production: version without a tag' same "$(result)" '1 0 0'

new_project
save STAGING_REGISTRY=$S STAGING_REPOSITORY=my-app \
  PRODUCTION_REGISTRY=$R PRODUCTION_REPOSITORY=my-app
run production '' '' 9.9.9
check 'production: no versions stops' same "$(result)" '1 0 0'
check 'production: no versions is explained' has "$err" 'no versions yet'

new_release
INSPECT_ERROR='failed to authorize: 401 Unauthorized' run production '' '' '' y
check 'production: login error stops' same "$(result)" '1 0 0'

new_release
rm -rf "$ORIGIN"
run production '' '' ''
check 'production: works offline' same "$(result)" '0 1 0'
check 'production: offline warns' has "$err" 'git fetch failed'

new_release
g switch -q develop
commit wrong
staged HEAD sha256:wrong
g tag -f v1.5.0 > /dev/null
run production '' '' '' y
check 'production: tag differs from GitHub' same "$(result)" '1 0 0'
check 'production: tag differs from GitHub is explained' has "$err" 'not the same as on GitHub'

new_release
g push -q origin :refs/tags/v1.5.0
run production '' '' '' y
check 'production: tag is not on GitHub' same "$(result)" '1 0 0'
check 'production: tag is not on GitHub is explained' has "$err" 'not on GitHub'

new_release
g commit -q --allow-empty -m unpushed
echo new > "$P/page"
g commit -qam unpushed
g tag v1.6.0
rm -rf "$ORIGIN"
run production '' '' '' y
check 'production: offline fresh build needs a pushed commit' same "$(result)" '1 0 0'
check 'production: offline fresh build says to push' has "$err" 'git push'

new_release
g tag v1
g push -q origin v1
git -C "$ORIGIN" tag -f v1 develop~1 > /dev/null
run production '' '' ''
check 'production: a moved v1 tag does not matter' same "$(result)" '0 1 0'
check 'production: a failed fetch shows why' has "$err" 'would clobber existing tag'

new_release ''
save LOCAL_REPOSITORY=l
input=()
for step in "registry:$R" 'name:my-app' "staging registry:$S" 'staging name:my-app' \
  'version:' 'fresh build:y'; do
  run production ${input[@]+"${input[@]}"}
  check "production: end of input at ${step%%:*}" same "$(result)" '1 0 0'
  check "production: end of input at ${step%%:*} is explained" has "$err" 'Aborted: no input.'
  save LOCAL_REPOSITORY=l
  # A value that matches the default is accepted with Enter.
  case ${step#*:} in my-app) input+=('') ;; *) input+=("${step#*:}") ;; esac
done

fi

# --- wrapper -----------------------------------------------------------------

if part wrapper; then

# Writes $CURL_BODY to the path after --output.
cat > "$TMP/bin/curl" <<'CURL'
#!/usr/bin/env bash
echo "$*" >> "$CURL_LOG"
[ "${CURL_FAIL:-}" != 1 ] || { echo 'curl: (22) error' >&2; exit 22; }
while [ $# -gt 0 ]; do
  [ "$1" != --output ] || cp "$CURL_BODY" "$2"
  shift
done
CURL
chmod +x "$TMP/bin/curl"
export CURL_LOG=$TMP/curl.log CURL_BODY=$SCRIPT
sed '$d' "$SCRIPT" > "$TMP/cut-off.sh"

new_wrapper() { # [sed expression]: a new project with the wrapper in place
  new_project
  : > "$CURL_LOG"
  WRAPPER=$P/docker/bin/build.sh
  sed "${1:-}" "$ROOT/templates/docker/build.sh" > "$WRAPPER"
}
saved() { echo "$P/docker/bin/.build-script-${1:-v1}.sh"; }
run_wrapper() { # <input line...>
  local input
  input=$(printf '%s\n' "$@"; echo .)
  run_raw "${input%.}" env -u BUILD_PROJECT_DIR -u BUILD_IMAGE_NAME "$BUILD_SH" "$WRAPPER"
}
url() { echo "https://raw.githubusercontent.com/mssio/github-workflows/$1/docker/build.sh"; }

new_wrapper
run_wrapper local ''
check 'wrapper: succeeds' same "$status" 0
check 'wrapper: builds' has "$log" '--tag my-app:local'
check 'wrapper: shows the version' same "${out%%$'\n'*}" 'Using build script v1'
check 'wrapper: downloads v1' has "$(cat "$CURL_LOG")" "$(url v1)"
check 'wrapper: saves a copy' cmp "$(saved)" "$SCRIPT"
check 'wrapper: leaves nothing behind' same "$(g status --porcelain -uall)" '?? docker/bin/build.sh'
check 'wrapper: leaves no temporary file' same \
  "$(find "$P/docker/bin" -name '.build-script-*' | wc -l | tr -d ' ')" 1
CURL_FAIL=1 run_wrapper local ''
check 'wrapper: works offline with a saved copy' same "$status" 0
check 'wrapper: offline warns' has "$err" 'saved copy'

new_wrapper
echo 'echo old' > "$(saved)"
run_wrapper local ''
check 'wrapper: replaces an old copy' cmp "$(saved)" "$SCRIPT"

new_wrapper
CURL_FAIL=1 run_wrapper local ''
check 'wrapper: offline without a copy stops' same "$status $log" '1 '
check 'wrapper: offline without a copy is explained' has "$err" 'Could not download'

new_wrapper
cp "$SCRIPT" "$(saved)"
CURL_BODY=$TMP/cut-off.sh run_wrapper local ''
check 'wrapper: ignores an incomplete download' same "$status" 0
check 'wrapper: keeps the copy after an incomplete download' cmp "$(saved)" "$SCRIPT"
check 'wrapper: incomplete download warns' has "$err" 'saved copy'

new_wrapper
CURL_BODY=$TMP/cut-off.sh run_wrapper local ''
check 'wrapper: incomplete first download stops' same "$status $log" '1 '
check 'wrapper: incomplete first download is not saved' same \
  "$(find "$P/docker/bin" -name '.build-script-*')" ''

new_wrapper 's/^SCRIPT_VERSION=.*/SCRIPT_VERSION="v1.2.0"/'
cp "$SCRIPT" "$(saved v1)"
CURL_FAIL=1 run_wrapper local ''
check 'wrapper: never uses a copy of another version' same "$status $log" '1 '

sha=0123456789abcdef0123456789abcdef01234567
new_wrapper "s/^SCRIPT_VERSION=.*/SCRIPT_VERSION=\"$sha\"/"
run_wrapper local ''
check 'wrapper: full commit works' same "$status" 0
check 'wrapper: downloads the full commit' has "$(cat "$CURL_LOG")" "$(url $sha)"

new_wrapper
run_raw $'local\n\n' "$BUILD_SH" -c 'cd "$1" && CDPATH=. "$2" docker/bin/build.sh' sh "$P" "$BUILD_SH"
check 'wrapper: works with CDPATH set' same "$status" 0

new_wrapper 's/^IMAGE_NAME=.*/IMAGE_NAME="shop"/'
run_wrapper local ''
check 'wrapper: uses the image name' has "$log" '--tag shop:local'

fi

# -----------------------------------------------------------------------------

echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
