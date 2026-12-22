#!/usr/bin/env bash
# Runs the shell inside the workflow files against throwaway git repos, with a
# fake `gh`. Needs bash, git, jq and ruby.
#
# Usage: bash tests/run.sh [bump|auto-tag|release]...
# With no names it runs every part. Parts are independent, so they can run at
# the same time in separate processes.

# `${{ }}` and `$(...)` in single quotes are text to compare, not shell.
# shellcheck disable=SC2016

set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
AUTO_TAG=$ROOT/.github/workflows/auto-tag.yml
RELEASE=$ROOT/.github/workflows/release.yml
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
passed=0 failed=0 repos=0

# Keep the developer's own git settings out of the tests.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_COMMITTER_DATE='2026-01-01T00:00:00Z' GIT_AUTHOR_DATE='2026-01-01T00:00:00Z'

mkdir "$TMP/bin"
cat > "$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  'release view') grep -qxF -- "$3" "$GH_RELEASES" ;;
  'release create')
    [ "${GH_FAIL:-}" != 1 ] || { echo 'fake gh: create failed' >&2; exit 1; }
    [[ "${*:4} " == "--verify-tag --title $3 --generate-notes "* ]] ||
      { echo "fake gh: wrong options: $*" >&2; exit 2; }
    echo "$3" >> "$GH_RELEASES"
    echo "${*:8}" > "$GH_RELEASES.options" ;;
  *) echo "fake gh: unexpected: $*" >&2; exit 2 ;;
esac
GH
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

# --- helpers -----------------------------------------------------------------

parts=" ${*:-bump auto-tag release} "
for part in $parts; do
  case $part in
    bump | auto-tag | release) ;;
    *) echo "unknown part: $part" >&2; exit 2 ;;
  esac
done
part() { [[ $parts == *" $1 "* ]]; }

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

step_script() { # <workflow> <job> <step-id>
  ruby -ryaml -e '
    steps = YAML.load_file(ARGV[0]).dig("jobs", ARGV[1], "steps") || []
    step = steps.find { |s| s["id"] == ARGV[2] } or abort "no step #{ARGV[2]}"
    print step.fetch("run")' "$@"
}

yaml() { # <workflow> <key...>: prints the value as JSON, `on` works as a key
  ruby -ryaml -rjson -e '
    file, *keys = ARGV
    doc = YAML.load_file(file)
    doc["on"] = doc.delete(true) if doc.key?(true)
    puts JSON.generate(keys.reduce(doc) { |node, key| node&.fetch(key, nil) })' "$@" 2>&1
}

checkout_with() { # <workflow> <job>: prints each checkout step as JSON
  yaml "$1" jobs "$2" steps |
    jq -c '.[] | select(.uses // "" | startswith("actions/checkout@")) | [.uses, .with]'
}

step() { # <workflow> <job> <step-id> <key>: prints part of a step as JSON
  yaml "$1" jobs "$2" steps |
    jq -cS --arg id "$3" --arg key "$4" '.[] | select(.id == $id) | .[$key]'
}

all_strict() { # <workflow>: every script stops at the first error
  same "$(yaml "$1" jobs | jq -c '
    [.[].steps[]? | select(.run) | .run | startswith("set -euo pipefail\n")] | unique')" '[true]'
}

new_repo() {
  repos=$((repos + 1))
  git init -q --bare -b main "$TMP/origin$repos"
  git init -q -b main "$TMP/clone$repos"
  cd "$TMP/clone$repos" || exit 1
  git config user.name Tester
  git config user.email tester@example.com
  git remote add origin "$TMP/origin$repos"
  export GH_RELEASES=$TMP/releases$repos
  : > "$GH_RELEASES"
  commit
}

commit() { git commit -q --allow-empty -m "commit" && git push -q origin main; }

tag() { # <tag...>: annotated tags on HEAD, pushed
  local t
  for t in "$@"; do git tag -a "$t" -m "$t" && git push -q origin "refs/tags/$t"; done
}

run_step() { # <workflow> <job> <step-id>: sets $status, $log and $out
  export GITHUB_OUTPUT=$TMP/output
  : > "$GITHUB_OUTPUT"
  if step_script "$@" > "$TMP/step.sh" 2> "$TMP/step.err"; then
    log=$(bash "$TMP/step.sh" 2>&1)
    status=$?
  else
    log=$(cat "$TMP/step.err")
    status=127
  fi
  out=$(cat "$GITHUB_OUTPUT")
}

remote_tags() { git ls-remote --tags --refs origin | sed 's|.*refs/tags/||' | sort | xargs; }
remote_commit() { # <tag>: the commit it points at on origin
  git ls-remote origin "refs/tags/$1" "refs/tags/$1^{}" | tail -n 1 | cut -f 1
}

# --- auto-tag: bump ----------------------------------------------------------

if part bump; then

bump_is() { # <labels-json> <level> [<PR author>]
  export PR_LABELS=$1 PR_AUTHOR=${3:-someone}
  run_step "$AUTO_TAG" auto-tag bump
  same "$status $out" "0 level=$2" || { echo "$log"; return 1; }
}

new_repo
check 'bump: release:major' bump_is '["release:major"]' major
check 'bump: major' bump_is '["major"]' major
check 'bump: release:minor' bump_is '["release:minor"]' minor
check 'bump: minor' bump_is '["minor"]' minor
check 'bump: release:patch' bump_is '["release:patch"]' patch
check 'bump: patch' bump_is '["patch"]' patch
check 'bump: ignores case and spaces' bump_is '[" Release:Minor "]' minor
check 'bump: highest label wins' bump_is '["patch","release:major","minor"]' major
check 'bump: no labels' bump_is '[]' none
check 'bump: unrelated labels' bump_is '["bug","release:skip"]' none
check 'bump: odd label text' bump_is '["it'\''s \"odd\" $(touch pwned)","patch"]' patch
check 'bump: label text is never executed' test ! -e pwned
check "bump: ignores Dependabot's own major label" bump_is '["dependencies","major"]' none 'dependabot[bot]'
check 'bump: release: labels work on Dependabot PRs' \
  bump_is '["major","release:patch"]' patch 'dependabot[bot]'

fi

# --- auto-tag: release -------------------------------------------------------

if part auto-tag; then

release() { # <level> [<PR number>]: runs the step for the commit in $sha
  export BUMP_LEVEL=$1 MERGE_SHA=$sha PR_NUMBER=${2:-7} GH_TOKEN=fake
  run_step "$AUTO_TAG" auto-tag release
}

released() { # <tag> [<commit>]: the last run released it from there, or from $sha
  { same "$status" 0 &&
    same "$(sort <<< "$out" | xargs)" "released=true tag=$1" &&
    same "$(remote_commit "$1")" "${2:-$sha}" &&
    same "$(grep -cxF -- "$1" "$GH_RELEASES")" 1; } || { echo "$log"; return 1; }
}

refused() { # the last run failed without reporting or creating a release
  { [ "$status" -ne 0 ] && [ "$status" -ne 127 ] && same "$out" '' &&
    same "$(cat "$GH_RELEASES")" ''; } || { echo "status $status: $log"; return 1; }
}

nothing_new() { # <tags>: the last run succeeded but released nothing
  { same "$status $out" '0 released=false' && same "$(cat "$GH_RELEASES")" '' &&
    same "$(remote_tags)" "$1"; } || { echo "$log"; return 1; }
}

options_are() { same "$(cat "$GH_RELEASES.options")" "$1"; }

pr_tag() { # <tag> <PR number>: a tag on HEAD as another PR's run would make it
  git tag -a "$1" -m "Release $1 (PR #$2)" && git push -q origin "refs/tags/$1"
}

next_is() { # <existing tags> <level> <expected>
  new_repo
  # shellcheck disable=SC2086 # a list of tags
  tag $1
  commit
  sha=$(git rev-parse HEAD)
  release "$2"
  released "$3"
}

check 'release: first patch' next_is '' patch v0.0.1
check 'release: first release has no notes start' options_are '--latest=true'
check 'release: first minor' next_is '' minor v0.1.0
check 'release: first major' next_is '' major v1.0.0
check 'release: patch' next_is v1.2.3 patch v1.2.4
check 'release: minor' next_is v1.2.3 minor v1.3.0
check 'release: major' next_is v1.2.3 major v2.0.0
check 'release: sorts versions as numbers' next_is 'v1.9.0 v1.10.0' patch v1.10.1
check 'release: ignores other tags' \
  next_is 'v1.2.3 v1.3.0-rc1 v1 v01.9.9 v1.2.3.4' patch v1.2.4
check 'release: tag is annotated by the bot' same \
  "$(git for-each-ref --format='%(objecttype) %(taggername) %(contents:subject)' refs/tags/v1.2.4)" \
  'tag github-actions[bot] Release v1.2.4 (PR #7)'
check 'release: latest, with notes since the last version' \
  options_are '--latest=true --notes-start-tag v1.2.3'

new_repo
git tag v1.2.3 && git push -q origin v1.2.3
commit
sha=$(git rev-parse HEAD)
release patch
check 'release: counts lightweight tags' released v1.2.4

new_repo
tag v1.2.3
sha=$(git rev-parse HEAD)
release patch
check 're-run: reuses the tag and creates the missing release' released v1.2.3
release patch
check 're-run: keeps an existing release' released v1.2.3
check 're-run: adds no tag' same "$(remote_tags)" v1.2.3

new_repo
git tag v1.2.3 && git push -q origin v1.2.3
sha=$(git rev-parse HEAD)
release patch
check 're-run: reuses a lightweight tag' released v1.2.3
check 're-run: adds no tag next to a lightweight one' same "$(remote_tags)" v1.2.3

new_repo
tag v1.2.3 v1.2.4
sha=$(git rev-parse HEAD)
release patch
check 're-run: uses the highest of several tags' released v1.2.4
check 're-run: adds no tag next to several' same "$(remote_tags)" 'v1.2.3 v1.2.4'

# PR #7 merges first, but the run for PR #8, merged right after it, tags first.
overtaken_by() { # <tag of PR #8> <level of PR #7>; sets $newer to #8's commit
  new_repo
  tag v1.2.3
  commit
  sha=$(git rev-parse HEAD)
  commit
  newer=$(git rev-parse HEAD)
  pr_tag "$1" 8
  release "$2"
}

overtaken_by v1.2.4 patch
check 'overtaken: patch is covered by a patch' nothing_new 'v1.2.3 v1.2.4'
check 'overtaken: says which version has the change' grep -q '::notice::.*v1\.2\.4' <<< "$log"
overtaken_by v1.3.0 minor
check 'overtaken: minor is covered by a minor' nothing_new 'v1.2.3 v1.3.0'
overtaken_by v2.0.0 minor
check 'overtaken: minor is covered by a major' nothing_new 'v1.2.3 v2.0.0'
overtaken_by v2.0.0 major
check 'overtaken: major is covered by a major' nothing_new 'v1.2.3 v2.0.0'
overtaken_by v1.2.4 minor
check 'overtaken: minor is not covered by a patch' released v1.3.0 "$newer"
overtaken_by v1.3.0 major
check 'overtaken: major is not covered by a minor' released v2.0.0 "$newer"
check 'overtaken: warns about the version that was too small' \
  grep -q '::warning::.*v1\.3\.0' <<< "$log"
check 'overtaken: notes include both PRs' options_are '--latest=true --notes-start-tag v1.2.3'
release major
check 'overtaken: re-run reuses its own tag' released v2.0.0 "$newer"
check 'overtaken: re-run adds no tag' same "$(remote_tags)" 'v1.2.3 v1.3.0 v2.0.0'
sha=$newer
release minor 8
check 'overtaken: the other PR still finds its own tag' released v1.3.0

export GH_FAIL=1
overtaken_by v1.2.4 major
unset GH_FAIL
check 'overtaken: release creation fails: run fails' refused
release major
check 'overtaken: release creation fails: re-run finishes it' released v2.0.0 "$newer"

shared_commit() { # <level of PR #7>: PR #8 has v1.2.4 on the same merge commit
  new_repo
  tag v1.2.3
  commit
  sha=$(git rev-parse HEAD)
  pr_tag v1.2.4 8
  release "$1"
}

shared_commit patch
check "shared commit: another PR's release is not reported again" nothing_new 'v1.2.3 v1.2.4'
shared_commit major
check 'shared commit: a bigger bump is still released' released v2.0.0

# PR #7 tagged v1.2.4 but creating its release failed; v1.2.5 is out since.
new_repo
tag v1.2.3
commit
sha=$(git rev-parse HEAD)
pr_tag v1.2.4 7
commit
pr_tag v1.2.5 8
release patch
check 'late release: created for its own tag' released v1.2.4
check 'late release: does not become the latest' options_are '--latest=false --notes-start-tag v1.2.3'

new_repo
tag v1.2.3
git tag v1.2.4 && git push -q origin v1.2.4 && git tag -d v1.2.4 > /dev/null
commit
sha=$(git rev-parse HEAD)
release patch
check 'race: refused when someone else pushed the tag' refused

new_repo
tag v1.2.3
commit
sha=$(git rev-parse HEAD)
export GH_FAIL=1
release patch
unset GH_FAIL
check 'release creation fails: run fails' refused
release patch
check 'release creation fails: re-run finishes it' released v1.2.4
check 'release creation fails: re-run adds no tag' same "$(remote_tags)" 'v1.2.3 v1.2.4'

# --- auto-tag: structure -----------------------------------------------------

# The tests above set the scripts' variables themselves. These check that the
# workflow fills them from the right GitHub data and passes the results on.
check 'auto-tag: bump gets the labels and author' same "$(step "$AUTO_TAG" auto-tag bump env)" \
  '{"PR_AUTHOR":"${{ github.event.pull_request.user.login }}","PR_LABELS":"${{ toJson(github.event.pull_request.labels.*.name) }}"}'
check 'auto-tag: release gets the merged PR' same "$(step "$AUTO_TAG" auto-tag release env)" \
  '{"BUMP_LEVEL":"${{ steps.bump.outputs.level }}","GH_TOKEN":"${{ github.token }}","MERGE_SHA":"${{ github.event.pull_request.merge_commit_sha }}","PR_NUMBER":"${{ github.event.pull_request.number }}"}'
check 'auto-tag: without a label only bump runs' same \
  "$(yaml "$AUTO_TAG" jobs auto-tag steps | jq -c 'map(.if)')" \
  "[null,\"steps.bump.outputs.level != 'none'\",\"steps.bump.outputs.level != 'none'\"]"
check 'auto-tag: job outputs' same "$(yaml "$AUTO_TAG" jobs auto-tag outputs)" \
  '{"released":"${{ steps.release.outputs.released }}","tag":"${{ steps.release.outputs.tag }}"}'
check 'auto-tag: workflow outputs' same \
  "$(yaml "$AUTO_TAG" on workflow_call outputs | jq -c 'map_values(.value)')" \
  "{\"released\":\"\${{ jobs.auto-tag.outputs.released || 'false' }}\",\"tag\":\"\${{ jobs.auto-tag.outputs.tag }}\"}"
check 'auto-tag: scripts stop at the first error' all_strict "$AUTO_TAG"

check 'auto-tag: takes no inputs or secrets' same \
  "$(yaml "$AUTO_TAG" on workflow_call | jq -c keys 2>&1)" '["outputs"]'
check 'auto-tag: only runs for merged PRs' same \
  "$(yaml "$AUTO_TAG" jobs auto-tag if)" '"github.event.pull_request.merged == true"'
check 'auto-tag: one at a time, none dropped' same \
  "$(yaml "$AUTO_TAG" jobs auto-tag concurrency)" '{"group":"auto-tag-release","queue":"max"}'
check 'auto-tag: permissions' same \
  "$(yaml "$AUTO_TAG" jobs auto-tag permissions)" '{"contents":"write"}'
check 'auto-tag: checkout has full history and no ref' same \
  "$(checkout_with "$AUTO_TAG" auto-tag)" '["actions/checkout@v7",{"fetch-depth":0}]'

fi

# --- release: move the major tag ---------------------------------------------

if part release; then

versions_repo() { # <version...>: one new commit per version
  local v
  new_repo
  for v in "$@"; do commit && tag "$v"; done
}

major_at() { # <version>: `v1` starts there on origin
  git tag v1 "$1^{commit}" && git push -q origin refs/tags/v1
}

move() { # <released tag>
  export TAG=$1
  run_step "$RELEASE" move-major move
}

moved() { # <major tag> <version>: the run succeeded and both are one commit
  { same "$status" 0 && same "$(remote_commit "$1")" "$(remote_commit "$2")"; } ||
    { echo "$log"; return 1; }
}

versions_repo v1.0.0
move v1.0.0
check 'move: creates the major tag' moved v1 v1.0.0

versions_repo v1.2.0 v1.3.0
major_at v1.2.0
move v1.3.0
check 'move: follows a new release' moved v1 v1.3.0

versions_repo v1.2.0 v1.3.0
major_at v1.3.0
move v1.2.0
check 'move: re-running an old release does not go back' moved v1 v1.3.0

versions_repo v1.9.0 v2.0.0
major_at v1.9.0
move v2.0.0
check 'move: a new major gets its own tag' moved v2 v2.0.0
check 'move: a new major leaves the old one alone' moved v1 v1.9.0

versions_repo v1.0.0 v10.0.0
move v1.0.0
check 'move: v1 is not confused with v10' moved v1 v1.0.0

versions_repo v1.3.0 v1.4.0-rc1
move v1.3.0
check 'move: ignores pre-releases' moved v1 v1.3.0

# --- release: structure ------------------------------------------------------

check 'release: trigger' same "$(yaml "$RELEASE" on)" \
  '{"pull_request_target":{"types":["closed"],"branches":["main"]}}'
check 'release: calls the local workflow' same \
  "$(yaml "$RELEASE" jobs tag uses)" '"./.github/workflows/auto-tag.yml"'
check 'release: tag permissions' same \
  "$(yaml "$RELEASE" jobs tag permissions)" '{"contents":"write"}'
check 'release: moves only after a release' same \
  "$(yaml "$RELEASE" jobs move-major if)" "\"needs.tag.outputs.released == 'true'\""
check 'release: move gets the released tag' same "$(step "$RELEASE" move-major move env)" \
  '{"TAG":"${{ needs.tag.outputs.tag }}"}'
check 'release: move waits for the tag' same "$(yaml "$RELEASE" jobs move-major needs)" '"tag"'
check 'release: scripts stop at the first error' all_strict "$RELEASE"
check 'release: move permissions' same \
  "$(yaml "$RELEASE" jobs move-major permissions)" '{"contents":"write"}'
check 'release: one move at a time' same \
  "$(yaml "$RELEASE" jobs move-major concurrency)" '{"group":"move-major-tag","queue":"max"}'
check 'release: checkout has full history and no ref' same \
  "$(checkout_with "$RELEASE" move-major)" '["actions/checkout@v7",{"fetch-depth":0}]'

fi

# -----------------------------------------------------------------------------

echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
