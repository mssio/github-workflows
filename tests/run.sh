#!/usr/bin/env bash
# Runs the shell inside the workflow files against throwaway git repos, with a
# fake `gh`. Needs bash, git, jq and ruby. Usage: bash tests/run.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
AUTO_TAG=$ROOT/.github/workflows/auto-tag.yml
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
    echo "$3" >> "$GH_RELEASES" ;;
  *) echo "fake gh: unexpected: $*" >&2; exit 2 ;;
esac
GH
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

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

bump_is() { # <labels-json> <level>
  export PR_LABELS=$1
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
# shellcheck disable=SC2016 # the $(...) must reach the script unexpanded
check 'bump: odd label text' bump_is '["it'\''s \"odd\" $(touch pwned)","patch"]' patch
check 'bump: label text is never executed' test ! -e pwned

# --- auto-tag: release -------------------------------------------------------

release() { # <level>: runs the step for the commit in $sha
  export BUMP_LEVEL=$1 MERGE_SHA=$sha PR_NUMBER=7 GH_TOKEN=fake
  run_step "$AUTO_TAG" auto-tag release
}

released() { # <tag>: the last run succeeded and everything points at $sha
  same "$status" 0 &&
    same "$(sort <<< "$out" | xargs)" "released=true tag=$1" &&
    same "$(remote_commit "$1")" "$sha" &&
    same "$(grep -cxF -- "$1" "$GH_RELEASES")" 1 || { echo "$log"; return 1; }
}

refused() { # the last run failed without reporting or creating a release
  [ "$status" -ne 0 ] && [ "$status" -ne 127 ] && same "$out" '' &&
    same "$(cat "$GH_RELEASES")" '' || { echo "status $status: $log"; return 1; }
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
tag v1.2.3 v1.2.4
sha=$(git rev-parse HEAD)
release patch
check 're-run: uses the highest of several tags' released v1.2.4
check 're-run: adds no tag next to several' same "$(remote_tags)" 'v1.2.3 v1.2.4'

new_repo
sha=$(git rev-parse HEAD)
commit
tag v1.3.0
release patch
check 'old run: refused when a later version has the change' refused
check 'old run: names the later version' grep -q '::error::.*v1\.3\.0' <<< "$log"
check 'old run: adds no tag' same "$(remote_tags)" v1.3.0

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

check 'auto-tag: takes no inputs or secrets' same \
  "$(yaml "$AUTO_TAG" on workflow_call | jq -c keys 2>&1)" '["outputs"]'
check 'auto-tag: only runs for merged PRs' same \
  "$(yaml "$AUTO_TAG" jobs auto-tag if)" '"github.event.pull_request.merged == true"'
check 'auto-tag: one at a time, none dropped' same \
  "$(yaml "$AUTO_TAG" jobs auto-tag concurrency)" '{"group":"auto-tag-release","queue":"max"}'
check 'auto-tag: permissions' same \
  "$(yaml "$AUTO_TAG" jobs auto-tag permissions)" '{"contents":"write"}'
check 'auto-tag: released is never empty' grep -q "|| 'false' }}\"$" \
  <<< "$(yaml "$AUTO_TAG" on workflow_call outputs released value)"
check 'auto-tag: checkout has full history and no ref' same \
  "$(checkout_with "$AUTO_TAG" auto-tag)" '["actions/checkout@v7",{"fetch-depth":0}]'

# -----------------------------------------------------------------------------

echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
