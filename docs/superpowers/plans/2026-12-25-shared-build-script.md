# Shared Build Script Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One shared script that builds staging images and copies the tested one to production, plus Kubernetes templates and docs for running it.

**Architecture:** Projects commit a small wrapper that downloads `docker/build.sh` from this repo at `v1` and runs it. The script asks for an environment, then builds locally, pushes `staging-<commit>`, or copies the staging image whose files match a version tag. Tests run both against throwaway git repos with fake `docker` and `curl`.

**Tech Stack:** POSIX sh, git, Docker buildx; bash for tests; shellcheck (in the actionlint 1.7.12 image); kubeconform v0.8.0; Kubernetes with Vault Agent Injector.

**Spec:** `docs/superpowers/specs/2026-12-25-shared-build-script-design.md`

## Global Constraints

- This repo is public. Use placeholders only: `registry.example.com`, `my-app`, `my-app-role`, `secret/data/my-app/config`, `db.example.internal`. No real hosts, Vault paths, project names or passwords, also not in tests, commits or the PR.
- `docker/build.sh` and the wrapper are POSIX `sh`: no arrays, `local`, `[[ ]]` or `pipefail`. They must work on macOS and Linux.
- Do not edit `.github/workflows/auto-tag.yml`, `.github/workflows/release.yml` or `tests/run.sh`.
- Pushed and local images are always built with `--platform linux/amd64`.
- Never push to a tag that exists. Only `<ref>: not found` from Docker means a tag is free.
- Copy with `--prefer-index=false`, by digest, and compare digests afterwards.
- Saved settings are read line by line, never sourced.
- Errors and warnings go to stderr. Every refusal exits 1 and says how to fix it.
- Work on the existing `shared-build-script` branch. End commit messages with the session's `Co-Authored-By` line. Do not push.

## Review Focus

- Registry pasted as `https://registry.example.com/`: scheme and trailing slashes are removed. (Task 1)
- `docker build` fails: the script exits non-zero and prints no success message. (Tasks 1 and 2)
- Detached HEAD on staging: works, and shows `commit` instead of a branch name. (Task 2)
- GitHub unreachable: warns and continues with the branches and tags known locally. (Tasks 2 and 3)
- Tags `v1`, `v1.10.0`, `v1.9.0` and `v2.0.0-rc1` together: the latest version is `v1.10.0`. (Task 3)

## Files

| File | Responsibility |
|---|---|
| `docker/build.sh` | The shared script |
| `templates/docker/build.sh` | The wrapper projects copy |
| `templates/k8s/{api,website,job,cronjob}.yaml` | Kubernetes templates |
| `docs/build-script.md` | Setting up and using the script |
| `docs/release-flow.md` | Branches, from feature to production |
| `docs/kubernetes.md` | Writing `deployment.yaml` |
| `docs/website-settings.md` | Reading `API_URL` at startup |
| `tests/build.sh` | Tests for script and wrapper |
| `.github/workflows/test.yml` | Also runs the new tests and checks |
| `README.md` | Overview, links, version rules |

---

### Task 1: Questions, saved settings and local builds

**Files:** Create `docker/build.sh`, `tests/build.sh`. Modify `.github/workflows/test.yml`.

**Interfaces:**
- Consumes env `BUILD_PROJECT_DIR` (absolute path of the project) and `BUILD_IMAGE_NAME` (default image name). If either is empty: exit 1, "Run this through docker/bin/build.sh in your project."
- Settings file: `$BUILD_PROJECT_DIR/docker/bin/.build.env`.
- Produces these functions in `docker/build.sh`:
  - `die <message>`: prints it to stderr and exits 1.
  - `read_line`: reads into `$LINE`; at end of input dies with `Aborted: no input.`
  - `ask_value <label> <default>`: result in `$ANSWER`. With a default, prompts `<label>: <default>. Correct? [Y/n] `; without one, or after `n`, prompts `<label>: ` until non-empty.
  - `ask_yes_no <question> <Y|N>`: the second argument is the default; returns 0 for yes. Repeats on anything other than y/yes/n/no/empty.
  - `clean_registry <value>`: prints it without `http://` or `https://` and without trailing slashes.
  - `load_settings`, `save_settings`: globals `STAGING_REGISTRY`, `STAGING_REPOSITORY`, `PRODUCTION_REGISTRY`, `PRODUCTION_REPOSITORY`, `LOCAL_REPOSITORY`. Settings are saved after each answer.
  - `build_image <ref> <--push|--load>`: runs `docker buildx build --platform linux/amd64 --tag <ref> <flag> .` in the project folder; dies if it fails.
  - `run_local`, `run_staging`, `run_production`. The last two die with "Not available yet." until Tasks 2 and 3.
- The file's last line is exactly `# end of shared build script`. The wrapper checks for it.
- Produces in `tests/build.sh`:
  - `new_project [tag...]`: bare `origin` plus a clone at `$P` with an empty `Dockerfile`, a `.gitignore` for `docker/bin/.build.env` and `docker/bin/.build-script-*`, one pushed commit on `main` with those tags, and the folder `docker/bin`. The path contains a space.
  - `run <line>...`: runs `${BUILD_SH:-sh} docker/build.sh` for `$P` from another folder, one input line per argument. Sets `$status`, `$out`, `$err`.
  - `check <name> <command...>`, `same <actual> <expected>`: same behavior as in `tests/run.sh`. Ends with `N passed, M failed`, exit 1 on any failure.
  - `settings`: prints the project's `.build.env`.
  - A fake `docker` first on `PATH`. It appends its arguments to `$DOCKER_LOG` and keeps pushed images as `<ref> <digest>` lines in `$IMAGES`:

| Call | Behavior |
|---|---|
| `buildx build ... --push .` | Adds `<ref> sha256:built` |
| `buildx build ... --load .` | Only logs |
| any build with `BUILD_FAIL=1` | Exits 1 |
| `buildx imagetools inspect <ref> --format '{{.Manifest.Digest}}'` | Prints the digest, or `ERROR: <ref>: not found` on stderr and exits 1 |
| inspect with `INSPECT_ERROR=<text>` | Prints `ERROR: <text>` on stderr, exits 1 |
| `buildx imagetools create --prefer-index=false -t <ref> <name>@<digest>` | Adds `<ref> <digest>`, or `<ref> $COPY_DIGEST` if set; exits 1 if the source digest is unknown |
| `imagetools create` without `--prefer-index=false` | Adds `<ref> sha256:changed` |
| anything else | Exits 2 |

- [ ] **Step 1: Write `tests/build.sh` with the helpers above and these failing tests**

| Test | Setup and input | Assertions |
|---|---|---|
| `local: builds and loads` | `run local ''` | status 0; log is `buildx build --platform linux/amd64 --tag my-app:local --load .` |
| `local: allows uncommitted changes` | edit `Dockerfile`; `run local ''` | status 0; image built |
| `local: name is remembered` | `run local n other`, then `run local ''` | second log line has `--tag other:local`; settings contain `LOCAL_REPOSITORY=other` |
| `local: other settings are kept` | settings with all five keys; `run local n other` | the other four lines are unchanged |
| `local: old settings become production` | settings `REGISTRY=r.example.com`, `REPOSITORY=old`; `run local ''` | settings contain `PRODUCTION_REGISTRY=r.example.com` and `PRODUCTION_REPOSITORY=old`, and no line starts with `REGISTRY=` or `REPOSITORY=` |
| `local: new settings beat old ones` | the same plus `PRODUCTION_REGISTRY=new.example.com`; `run local ''` | `PRODUCTION_REGISTRY=new.example.com` |
| `local: failed build` | `BUILD_FAIL=1`; `run local ''` | status 1; `$out` has no `Built` |
| `settings are not executed` | settings `LOCAL_REPOSITORY=$(touch hacked)`; `run local n my-app` | no file `hacked` in `$P` or the current folder |
| `environment: has no default` | `run '' prod local ''` | status 0; `$err` contains `local, staging or production` twice |
| `environment: end of input` | `run` with no lines | status 1; Docker not called; `$err` contains `Aborted: no input.` |
| `answers: asks again` | `run local maybe ''` | status 0; `$err` contains `Please answer y or n.`; builds `my-app:local` |
| `name: end of input` | `run local` | the same |
| `clean_registry` | `https://r.example.com//`, `http://r.example.com`, `r.example.com:5000/team/` | `r.example.com`, `r.example.com`, `r.example.com:5000/team` |
| `wrapper only` | run with `BUILD_PROJECT_DIR` empty | status 1; `$err` mentions `docker/bin/build.sh` |

`clean_registry` is tested by extracting that function from the script with `sed -n '/^clean_registry()/,/^}/p'`.

- [ ] **Step 2: Run them and see them fail**

Run: `bash tests/build.sh`. Expected: failures, because `docker/build.sh` does not exist.

- [ ] **Step 3: Write `docker/build.sh` with the functions above**

The environment prompt is `Environment (local / staging / production): `. On success, `run_local` prints `Built my-app:local. Nothing was pushed.` A comment at the top says what the script does and that projects run it through the wrapper.

- [ ] **Step 4: Run the tests in both shells**

Run: `bash tests/build.sh && BUILD_SH=dash bash tests/build.sh`. Expected: `0 failed` twice.

- [ ] **Step 5: Run them in CI**

In `test.yml`, add `bash tests/build.sh` after `bash tests/run.sh`, and append `tests/build.sh docker/build.sh` to the shellcheck command. Run that command locally. Expected: no output.

- [ ] **Step 6: Commit** as `Add the shared build script with local builds`.

---

### Task 2: Staging

**Files:** Modify `docker/build.sh`, `tests/build.sh`.

**Interfaces:**
- Consumes everything from Task 1.
- Produces:
  - `fetch_git`: `git fetch --quiet --tags origin`. If it fails, warns `Warning: could not reach GitHub; using the branches and tags known here.` and continues.
  - `require_clean`: dies if `git status --porcelain` prints anything, listing those files.
  - `lookup_image <ref>`: sets `$DIGEST`, empty if the image does not exist. Dies with Docker's message and a `docker login <registry>` hint on any error that does not contain `<ref>: not found`. Reads nothing from stdin.
  - `staging_tag <commit>`: prints `staging-` plus the first 12 characters.
- Test helper: `commit <file>` commits and pushes a new file on the current branch.

- [ ] **Step 1: Write the failing tests**

`R=registry.example.com`. The first run's input is `staging R ''`, which accepts the name `my-app`. `C` is `git rev-parse HEAD`, cut to 12 characters.

| Test | Setup | Assertions |
|---|---|---|
| `staging: builds <branch>`, for `feature/x`, `develop`, `release/1.5.0`, `hotfix/x` | pushed commit on that branch | status 0; log has `--tag R/my-app:staging-C --push`; `$out` has the branch name and `sha256:built` |
| `staging: detached HEAD` | `git switch --detach` | status 0; `$out` has `Building commit at C` |
| `staging: registry is remembered` | run, new commit, `run staging '' ''` | second image pushed to the same registry; settings have no `PRODUCTION_REGISTRY` value |
| `staging: cleans the registry` | input `https://R/` | settings have `STAGING_REGISTRY=R` |
| `staging: refuses changed files` | edit `Dockerfile` | status 1; no build; `$err` names `Dockerfile` |
| `staging: refuses untracked files` | new file `notes.txt` | status 1; no build; `$err` names `notes.txt` |
| `staging: ignores ignored files` | `.gitignore` committed with `*.local`; add `a.local` | status 0 |
| `staging: refuses an unpushed commit` | commit without pushing | status 1; no build; `$err` contains `git push` |
| `staging: already there` | `R/my-app:staging-C sha256:old` in `$IMAGES` | status 0; no build; `$out` has `sha256:old` |
| `staging: login error` | `INSPECT_ERROR='failed to authorize: 401 Unauthorized'` | status 1; no build; `$err` has that text and `docker login R` |
| `staging: network error` | `INSPECT_ERROR='dial tcp: lookup R: no such host'` | status 1; no build |
| `staging: misleading 404` | `INSPECT_ERROR='unexpected status from GET request: 404 Not Found'` | status 1; no build |
| `staging: offline` | remove the bare `origin` after pushing | status 0; `$err` has `could not reach GitHub` |
| `staging: failed build` | `BUILD_FAIL=1` | status 1; `$out` has no `Pushed` |
| `staging: end of input at <question>`, for registry and name | input cut there | status 1; Docker not called |

- [ ] **Step 2: Run them and see them fail**

Run: `bash tests/build.sh`. Expected: the staging tests fail with `Not available yet.`

- [ ] **Step 3: Implement `run_staging`**

Order: ask for registry and name, `fetch_git`, `require_clean`, check the commit is pushed, `lookup_image`, build, look the digest up. A commit is pushed if `git branch -r --contains HEAD` prints something. Print `Building <branch> at <commit> as <tag>`, then `Pushed <ref>` and `Digest: <digest>`.

- [ ] **Step 4: Run the tests in both shells and shellcheck**

Expected: `0 failed` twice; no shellcheck output.

- [ ] **Step 5: Commit** as `Build and push staging images`.

---

### Task 3: Production

**Files:** Modify `docker/build.sh`, `tests/build.sh`.

**Interfaces:**
- Consumes Tasks 1 and 2.
- Produces:
  - `latest_version`: prints the highest strict `vX.Y.Z` tag (no leading zeros), or nothing.
  - `ask_version`: sets `$VERSION` without the `v`. Prompts `Latest version: v1.5.0. Use it? [Y/n] `. After `n`, or with no tags, prompts `Version: ` until the input is `X.Y.Z` or `vX.Y.Z`. Dies if git has no tag `v$VERSION`.
  - `find_tested`: sets `$TESTED_DIGEST` (newest match, or empty) and `$ALL_TESTED` (every matching digest, space-separated).
- Question order: production registry, production name, staging registry and name if no staging registry is saved, version, and the fresh build question if needed.
- The staging registry prompt is `Staging registry (empty if there is no staging): `. An empty answer is not saved and skips the staging name.

- [ ] **Step 1: Write the failing tests**

Helper `release <branch> <version>`: merges the branch into `main` with `--no-ff`, tags it and pushes both. Helper `staged <commit> <digest>`: adds that commit's staging image to `$IMAGES`. Unless noted, all four registry settings are saved, with staging at `S=staging.example.com` and production at `R=registry.example.com`; `develop` is staged as `sha256:tested` and released as `v1.5.0`; the input is `production '' '' ''`.

| Test | Setup | Assertions |
|---|---|---|
| `production: copies the tested image` | default | status 0; no build; log has `buildx imagetools create --prefer-index=false -t R/my-app:1.5.0 S/my-app@sha256:tested`; `$IMAGES` has `R/my-app:1.5.0 sha256:tested` |
| `production: ignores local changes when copying` | edit `Dockerfile` | status 0 |
| `production: works from another branch` | on `feature/y` | status 0 |
| `production: copies a hotfix` | `v1.5.0` released; `hotfix/x` from `main` staged as `sha256:fix`, released as `v1.5.1` | `R/my-app:1.5.1 sha256:fix` |
| `production: uses the newest match` | the merge commit is also staged, as `sha256:newer`, with a later commit date | copies `sha256:newer` |
| `production: already there` | production has `sha256:tested` | status 0; no copy; `$out` has `already` |
| `production: already there, older match` | two matches; production has the older digest | status 0; no copy |
| `production: never overwrites a different image` | production has `sha256:other` | status 1; no copy |
| `production: never overwrites without a tested image` | nothing staged; production has `sha256:other` | status 1; no copy, no build |
| `production: hotfix not merged back` | `hotfix/x` released as `v1.5.1`; `develop` gets a commit, is staged and released as `v1.6.0` | with extra input `''`: status 1; no copy, no build; `$err` has `never on staging` |
| `production: fresh build needs a yes` | nothing staged; extra input `y`; on the tag | status 0; log has `--tag R/my-app:1.5.0 --push` |
| `production: fresh build checks the commit` | the same, from `develop` | status 1; no build; `$err` has `git switch --detach v1.5.0` |
| `production: fresh build checks for changes` | the same, on the tag, with an untracked file | status 1; no build |
| `production: no staging` | no staging settings; input `production '' '' '' '' y`; on the tag | builds; no `STAGING_REGISTRY` value saved |
| `production: asks for staging once` | no staging settings; input `production '' '' S '' ''` | copies; settings have `STAGING_REGISTRY=S` |
| `production: digest changed in the copy` | `COPY_DIGEST=sha256:bad` | status 1; `$err` has both digests and `Do not deploy` |
| `production: highest version` | tags `v1`, `v1.9.0`, `v1.10.0`, `v2.0.0-rc1`, all on the release | offers `v1.10.0` |
| `production: typed version` | input `production '' '' n 1.5 latest v1.5.0` | copies `1.5.0`; two `Invalid version` messages |
| `production: version without a tag` | input `production '' '' n 9.9.9` | status 1; no copy, no build |
| `production: no versions` | no tags; input `production '' '' 9.9.9` | status 1; `$err` says no version exists yet |
| `production: login error` | `INSPECT_ERROR='failed to authorize: 401 Unauthorized'` | status 1; no copy, no build |
| `production: offline` | remove the bare `origin` | status 0; warning shown |
| `production: end of input at <question>`, for registry, name, staging registry, staging name, version, fresh build | input cut there | status 1; no copy, no build |

- [ ] **Step 2: Run them and see them fail**

Run: `bash tests/build.sh`. Expected: the production tests fail with `Not available yet.`

- [ ] **Step 3: Implement `run_production`**

Matching commits, newest first:

```sh
tree=$(git rev-parse "v$VERSION^{tree}")
git log --all --format='%H %T' | awk -v tree="$tree" '$2 == tree { print $1 }'
```

Read that list with a here-document, not a pipe: `lookup_image` must be able to stop the script and set variables. Then follow the spec's table. After copying, `lookup_image` on production and compare with `$TESTED_DIGEST`. Print `Copied <ref>` and `Digest: <digest>`.

When no tested image matches, explain how to test it first: `git switch --detach v<version>`, run `staging`, check it, run `production` again. Then ask `Build <version> for production without testing it on staging? [y/N] `. A no exits 1.

- [ ] **Step 4: Run the tests in both shells and shellcheck**

Expected: `0 failed` twice; no shellcheck output.

- [ ] **Step 5: Commit** as `Copy tested images to production`.

---

### Task 4: The wrapper

**Files:** Create `templates/docker/build.sh`. Modify `tests/build.sh`, `.github/workflows/test.yml`.

**Interfaces:**
- Consumes from Task 1: `BUILD_PROJECT_DIR`, `BUILD_IMAGE_NAME`, and the last line `# end of shared build script`.
- Produces a file projects copy to `docker/bin/build.sh`, with `IMAGE_NAME="my-app"` and `SCRIPT_VERSION="v1"` at the top.
- URL: `https://raw.githubusercontent.com/mssio/github-workflows/$SCRIPT_VERSION/docker/build.sh`
- Saved copy: `docker/bin/.build-script-$SCRIPT_VERSION.sh`

- [ ] **Step 1: Write the failing tests**

Helper `run_wrapper <line>...` copies the wrapper into `$P/docker/bin/build.sh` and runs it from another folder. A fake `curl` logs its arguments and writes `$CURL_BODY` (default: this repo's `docker/build.sh`) to the path after `--output`, or exits 22 with `CURL_FAIL=1`.

| Test | Setup | Assertions |
|---|---|---|
| `wrapper: downloads and runs` | `run_wrapper local ''` | status 0; image `my-app:local` built; `$out` starts with `Using build script v1`; URL has `/v1/docker/build.sh`; saved copy exists |
| `wrapper: gets updates` | an old saved copy exists | saved copy equals the downloaded one |
| `wrapper: offline with a saved copy` | run once, then `CURL_FAIL=1` | status 0; `$err` has `saved copy` |
| `wrapper: offline without one` | `CURL_FAIL=1` | status 1; Docker not called |
| `wrapper: incomplete download` | saved copy exists; body without its last line | status 0; saved copy unchanged; warning shown |
| `wrapper: incomplete first download` | body without its last line | status 1; no saved copy |
| `wrapper: exact version` | `SCRIPT_VERSION="v1.2.0"`; a saved copy only for `v1`; `CURL_FAIL=1` | status 1: it never uses another version's copy |
| `wrapper: full commit` | `SCRIPT_VERSION` of 40 hex characters | URL contains it; status 0 |
| `wrapper: image name` | `IMAGE_NAME="shop"` | builds `shop:local` |
| `wrapper: leaves nothing behind` | any run | `git status --porcelain` shows only `docker/bin/build.sh` |

- [ ] **Step 2: Run them and see them fail**

Run: `bash tests/build.sh`. Expected: the wrapper tests fail because the template is missing.

- [ ] **Step 3: Write the wrapper**

Download with `curl --fail --silent --show-error --location --proto '=https' --connect-timeout 5 --max-time 30 --output <temp> <url>`. The temporary file is `docker/bin/.build-script-$SCRIPT_VERSION.sh.$$`, so `mv` is atomic and Git ignores it; a trap removes it. Accept it only if its last line is the marker. Export the two variables and `exec sh` the saved copy.

- [ ] **Step 4: Run the tests in both shells; add the wrapper to the shellcheck command in `test.yml` and run it**

Expected: `0 failed` twice; no shellcheck output.

- [ ] **Step 5: Commit** as `Add the wrapper that projects copy`.

---

### Task 5: Kubernetes templates and guide

**Files:** Create `templates/k8s/api.yaml`, `website.yaml`, `job.yaml`, `cronjob.yaml` and `docs/kubernetes.md`. Modify `.github/workflows/test.yml`.

**Interfaces:** Produces templates named `my-app`, using `registry.example.com/my-app:1.0.0`. Comments mark each line that differs per environment with `# per environment`.

- [ ] **Step 1: Add the failing CI check to `test.yml`**

```sh
docker run --rm -v "$PWD/templates/k8s:/k8s" ghcr.io/yannh/kubeconform:v0.8.0 \
  -strict -summary -kubernetes-version 1.34.0 /k8s
```

Run it locally. Expected: it fails or reports 0 resources, because there are no templates.

- [ ] **Step 2: Write the templates**

All pods: `runAsNonRoot: true`, `seccompProfile: RuntimeDefault`. All containers: `allowPrivilegeEscalation: false`, `capabilities: drop: ["ALL"]`.

| | `api` | `website` | `job` / `cronjob` |
|---|---|---|---|
| Replicas | 2 | 2 | none |
| Port | 8080, named `http` | 8080, named `http` | none |
| Settings | Vault file, `args: ["--config", "/vault/secrets/config.txt"]` | env `API_URL: "https://api.example.com"` | same as `api` |
| Readiness | `tcpSocket` on `http`, with a commented `httpGet` on `/healthz` | `httpGet` on `/` | none |
| Requests | 50m CPU, 64Mi | 10m CPU, 32Mi | 50m CPU, 64Mi |
| Limits | 500m CPU, 256Mi | 200m CPU, 128Mi | 500m CPU, 256Mi |

Vault, in `api`, `job` and `cronjob`, all under `vault.hashicorp.com/`: `agent-inject: "true"`, `agent-init-first: "true"`, `role`, `agent-service-account-token-volume-name: "vault-token"`, `agent-inject-secret-config.txt` and `agent-inject-template-config.txt`. The template writes `DATABASE_HOST`, `DATABASE_USERNAME`, `DATABASE_PASSWORD={{ .Data.data.database_password }}`, `DATABASE_NAME`, and for `api` also `LISTEN_ADDR=:8080`. The pod sets `serviceAccountName: my-app` and a projected volume `vault-token` (path `token`, audience `vault`, 3600 seconds).

Jobs also set `agent-pre-populate-only: "true"`, `restartPolicy: Never` and `backoffLimit: 2`. The Job is named `my-app-1-0-0` and has `ttlSecondsAfterFinished: 86400`. The CronJob has `schedule: "0 2 * * *"`, `timeZone: "Etc/UTC"` and `concurrencyPolicy: Forbid`.

- [ ] **Step 3: Validate**

Run the Step 1 command. Expected: `4 resources found in 4 files - Valid: 4, Invalid: 0, Errors: 0, Skipped: 0`.

- [ ] **Step 4: Write `docs/kubernetes.md`**

Sections, in order:
1. **Pick a template:** a table from project type to file.
2. **Fill it in:** each part explained with a short excerpt: names and labels (selector and pod labels must match, and the selector cannot change later), image, settings, Vault, security, readiness, CPU and memory.
3. **Vault:** what each annotation does; what must exist first (role, policy, service account); why the token's audience is `vault`; which values are secret and which can be written plainly.
4. **What changes per environment:** registry, image tag (`staging-<commit>` or `1.5.0`), Vault role and path, hosts, replicas. Keep one file per environment.
5. **Deploy:** `kubectl diff -f`, `kubectl apply -f`, `kubectl rollout status`. Roll back by restoring the old version in the file and applying it.
6. **Jobs:** a finished Job cannot be edited, so use a new name per run; why Vault runs only before the job.
7. **CPU and memory:** the numbers are starting points; check `kubectl top pod`. Too little memory gets the container killed; too little CPU only slows it.
8. **Stricter: pin the digest:** `image: registry.example.com/my-app:1.5.0@sha256:...`, with the digest the build script prints.
9. **If it does not start:** `ImagePullBackOff`, stuck in `Init` (Vault role or path), not ready (port or address), `CreateContainerConfigError` (image runs as root or a named user), `OOMKilled`.

- [ ] **Step 5: Check for private details**

Run: `git grep -nE '([0-9]{1,3}\.){3}[0-9]{1,3}' -- docs/*.md templates`. Expected: no output. Read the diff for real names too.

- [ ] **Step 6: Commit** as `Add Kubernetes templates and guide`.

---

### Task 6: Website settings guide

**Files:** Create `docs/website-settings.md`.

**Interfaces:** Produces the pattern later used by the two websites: `API_URL` in the container becomes `window.APP_CONFIG.apiUrl` in the browser.

- [ ] **Step 1: Write the guide with these complete snippets**

- `docker/nginx/40-write-config.sh`, copied executable to `/docker-entrypoint.d/`: exits 1 if `API_URL` is empty, or is not an `http(s)://` URL made only of `A-Z a-z 0-9 . _ ~ : / -`. Otherwise writes `window.APP_CONFIG = { apiUrl: "<API_URL>" };` to `/tmp/config.js`. The check keeps quotes and scripts out of the file.
- nginx: `location = /config.js` with `alias /tmp/config.js;`, `default_type application/javascript;` and `add_header Cache-Control "no-store";`
- `index.html`: `<script src="/config.js"></script>` before the app's own script.
- App code: `window.APP_CONFIG?.apiUrl ?? import.meta.env.VITE_API_URL`, an error if both are missing, and the TypeScript declaration for `window.APP_CONFIG`.
- Local development: an empty `public/config.js`, so the dev server has a file to serve and falls back to `VITE_API_URL`.
- Dockerfile: the `COPY --chmod=755` line, and removal of the `.env.production` check.

State near the top: until a site does this, do not copy its staging image to production, because production would call the staging API.

- [ ] **Step 2: Try the snippets in a scratch folder outside the repo**

Build an image from `nginxinc/nginx-unprivileged` using the guide's snippets and an `index.html`, then check:

| Command | Expected |
|---|---|
| `curl -i localhost:18080/config.js` with `API_URL=https://api.example.com` | 200, that URL, `Cache-Control: no-store`, `application/javascript` |
| the same image with another `API_URL` | the other URL |
| no `API_URL` | container exits non-zero with a clear message |
| `API_URL='https://x";alert(1)//'` | container exits non-zero |

The nginx entrypoint runs these scripts inside a pipe, so confirm that a failing script really stops the container. If it does not, change the snippet to `kill 1` before exiting and test again. Remove the containers and image.

- [ ] **Step 3: Commit** as `Document website settings at startup`.

---

### Task 7: Guides, README and a real run

**Files:** Create `docs/build-script.md`, `docs/release-flow.md`. Modify `README.md`.

**Interfaces:** Consumes the finished script, wrapper and templates. Copy prompts and messages from their actual output.

- [ ] **Step 1: Write `docs/build-script.md`**

Set up (copy the wrapper with `curl`, set `IMAGE_NAME`, add both patterns to `.gitignore` and `.dockerignore`, `docker login`); one example run per environment; where settings are saved; following `v1` or pinning a version or full commit, and what each means for trust; moving from an old copy; turning on tag immutability in the registry; and a table of each refusal with its fix. Say that ignored files such as `.env` are not checked but can end up in an image.

- [ ] **Step 2: Write `docs/release-flow.md`**

Cover every bullet under `release-flow.md` in the spec, including its diagram, with the Git and script commands for: feature, release, optional release branch, hotfix, and one-time setup. Add: what to do when production says the code was never on staging.

- [ ] **Step 3: Update `README.md`**

New introduction covering workflows, build script and Kubernetes. Keep the auto-tag section's content. Add short sections linking to the four guides. Under "Which version to use", list the breaking changes from the spec's "Existing users" section and say a `v2` caused by one part may need nothing from users of the other. Under "Working on this repo", add `bash tests/build.sh`, the full shellcheck command and the kubeconform command.

- [ ] **Step 4: Run the script against two real local registries**

In a scratch folder outside the repo, start two `registry:2` containers on `127.0.0.1:5611` and `127.0.0.1:5612`, and make a small git project with a bare `origin`, `develop` and `main`. Call `docker/build.sh` directly with the two `BUILD_` variables, since `v1` does not have it yet. Expected:

1. `staging` from `develop` pushes, and a second run says it is already there.
2. After a `--no-ff` merge and tag `v1.0.0`, `production` copies it, and `docker buildx imagetools inspect` shows the same digest in both.
3. A second `production` run says it is already there.
4. With the production registry stopped, `production` for a new version fails and pushes nothing.

Remove the containers, the images and the folder. If anything differs, fix the script and add a test.

- [ ] **Step 5: Run every check**

```sh
bash tests/run.sh
bash tests/build.sh
BUILD_SH=dash bash tests/build.sh
docker run --rm -v "$PWD:/repo" -w /repo rhysd/actionlint:1.7.12 -color
docker run --rm -v "$PWD:/repo" -w /repo --entrypoint shellcheck rhysd/actionlint:1.7.12 \
  tests/run.sh tests/build.sh docker/build.sh templates/docker/build.sh
docker run --rm -v "$PWD/templates/k8s:/k8s" ghcr.io/yannh/kubeconform:v0.8.0 \
  -strict -summary -kubernetes-version 1.34.0 /k8s
git diff --exit-code origin/main -- .github/workflows/auto-tag.yml .github/workflows/release.yml tests/run.sh
```

Expected: no failures, 4 valid templates, and an empty final diff. Check that every relative link in the README and guides opens an existing file.

- [ ] **Step 6: Commit** as `Document the build script and release flow`.

---

## After the last task

Ask the owner before pushing or opening the PR. The PR needs the label `release:minor` before it is merged, which gives `v1.1.0` and moves `v1`. After that release, run the wrapper once in a scratch project to confirm the real download works. The skill and the four projects are separate work, as the spec's Rollout says.
