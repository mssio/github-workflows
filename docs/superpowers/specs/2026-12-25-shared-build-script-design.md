# Shared Docker build script and Kubernetes docs: design

Size: project (a script, a wrapper, templates, docs and tests).

This repo is public. Everything here uses placeholders such as
`registry.example.com`. Never commit real registry hosts, Vault paths or roles,
database hosts or passwords.

## Intent

Several projects carry their own copy of one interactive script that builds a
Docker image and pushes it. The copies differ only in the image name, yet every
fix has to be repeated in each. The script moves here, so a fix reaches every
project, just as `auto-tag.yml@v1` already works.

The script also learns about environments: it asks for local, staging or
production first and remembers the registry and image name for each. The docs
explain how to run the resulting image on Kubernetes.

## Goals

- A fix released here is used by every project on its next run.
- Production runs exactly the image that was tested on staging.
- A version number always means the same image.
- Someone can write a correct `deployment.yaml` from the docs and templates.

## Non-goals

- Deploying. The script stops once the image is in the registry.
- Building images in GitHub Actions, or images for unmerged PRs.
- Managing secrets. Kubernetes and Vault do that, outside the image.
- Service, Ingress, Helm or Kustomize files.
- Changing the projects themselves (see Rollout).

## It has failed if

- Production gets an image that differs from the tested one without anyone
  being told.
- A pushed version gets overwritten.
- A private detail lands in this repo.

## Approaches

| Way | Trade-off |
|---|---|
| A. Small wrapper that downloads the script at `v1` | Fixes arrive automatically; so does a bad release |
| B. Full copy plus an update command | Works offline; copies drift apart |
| C. Git submodule | Exact version in git; extra clone step, manual updates |

**Picked by the owner: A.** It is the only one where a fix reaches every project
without touching each one.

## Decided with the owner

- The same image runs in every environment.
- `local` images are loaded into local Docker and never pushed.
- Production gets a copy of the staging image. A fresh production build is
  offered only if that version was never pushed to staging.
- One `main` branch. Merging a labeled PR creates the version; staging is built
  after that, the client reviews it, then it goes to production.
- Never overwrite a version. Compare digests after copying.
- Refuse to push from uncommitted changes or the wrong commit.
- The repo keeps its name.

## Files

```
docker/build.sh                  the shared script
templates/docker/build.sh        the wrapper that projects copy
templates/k8s/api.yaml           Deployment, settings from Vault
templates/k8s/website.yaml       Deployment, only API_URL
templates/k8s/job.yaml           Job, settings from Vault
templates/k8s/cronjob.yaml       the same on a schedule
docs/build-script.md             setup, use, fixing problems
docs/release-flow.md             from PR to production, urgent fixes
docs/kubernetes.md               writing deployment.yaml
docs/website-settings.md         reading API_URL at startup
tests/build.sh                   tests for the script and wrapper
```

`README.md` gets a short section on each, linking to the docs. `test.yml` also
runs `tests/build.sh`, shellchecks the new scripts and validates the templates.

## The wrapper

Committed in each project as `docker/bin/build.sh`, so the command stays the same.
It is never updated automatically, so it does as little as possible. Two settings
at the top:

```sh
IMAGE_NAME="my-app"   # default image name
SCRIPT_VERSION="v1"   # or an exact version such as v1.2.0
```

It then:

1. Prints `Using build script <SCRIPT_VERSION>`.
2. Downloads `docker/build.sh` at that version from
   `raw.githubusercontent.com` over HTTPS, with a short timeout.
3. Checks that the download is complete: the last line of the shared script is a
   fixed marker comment. Only then does it replace the saved copy,
   `docker/bin/.build-script-<SCRIPT_VERSION>.sh`.
4. If the download fails, warns and uses the saved copy for that version. With no
   saved copy, it stops.
5. Runs the saved copy with `sh`, passing `BUILD_PROJECT_DIR` and
   `BUILD_IMAGE_NAME`. These names are the contract between wrapper and script;
   changing them is a breaking change (`v2`).

Projects ignore `docker/bin/.build.env` and `docker/bin/.build-script-*` in both
`.gitignore` and `.dockerignore`.

GitHub may serve the old file for a few minutes after a release.

## The script

POSIX `sh`, needing only git, Docker with buildx, and standard tools. It keeps the
prompt style of today's script: show the saved value, Enter accepts it.

```
Environment (local / staging / production): staging
Registry: registry.example.com. Correct? [Y/n]
Image name: my-app. Correct? [Y/n]
Latest version: v1.5.0. Use it? [Y/n]
```

The environment is always asked and has no default, so Enter alone never picks
production. End of input stops the script before anything is built.

### Saved settings

`docker/bin/.build.env` holds plain `KEY=value` lines, read and never executed:
`STAGING_REGISTRY`, `STAGING_REPOSITORY`, `PRODUCTION_REGISTRY`,
`PRODUCTION_REPOSITORY` and `LOCAL_REPOSITORY`. Passwords are never stored;
`docker login` handles those.

Today's files have a single `REGISTRY` and `REPOSITORY`. They become the production
defaults, because that registry serves production now. They are still confirmed
like any other value.

### Local

Asks for the image name only. Builds whatever is in the working folder, changes
included, as `<name>:local` with `--load`. It uses `linux/amd64` like the pushed
images, because some Dockerfiles compile for amd64 only.

### Choosing a version (staging and production)

After fetching tags, the default is the version tag on the current commit, or
otherwise the highest `vX.Y.Z` tag. The first rule matters for urgent fixes, where
the right version is lower than the latest. A typed version may omit the `v`. The
image tag never has it.

### Staging

1. Stop if the version has no git tag, the current commit is not that tag, or there
   are uncommitted or untracked files. Say how to fix it, such as
   `git switch --detach v1.5.0`. Ignored files are not checked.
2. Stop if the version is already in the staging registry.
3. Build for `linux/amd64`, push, and print the image name and digest.

### Production

1. If staging has no saved settings, ask for them. An empty registry means the
   project has no staging.
2. Look the version up in both registries:

| On staging | In production | Result |
|---|---|---|
| yes | no | Copy it |
| yes | same digest | Say it is already there; succeed |
| yes | different digest | Stop with an error |
| no | yes | Stop: never overwrite |
| no | no | Say so and offer a fresh build, default No, with the staging checks |

3. Copy by digest, so the tested image is copied even if the staging tag moves:
   `docker buildx imagetools create --prefer-index=false -t <production>:<version> <staging>@<digest>`.
4. Read the digest back from production. If it differs, fail and say not to deploy
   that version.

Copying uses no local code, so it does not check the working folder.

`--prefer-index=false` is required. Tested with buildx 0.39.0 and two local
registries: without it, a plain single-platform image got a new digest; with it,
both plain images and images with build provenance kept theirs.

### Looking up a version

Only a "not found" answer counts as missing. A login, network or other error stops
the script and shows Docker's message, so an unreachable registry never looks like
a free version number.

Two people pushing the same version at the same moment could both pass this check.
The docs recommend turning on tag immutability in the registry where it exists.

## Documentation

**`release-flow.md`**
- PR: try `local`. Merge with a release label. Pull the tag, build `staging`,
  deploy, client reviews, copy to `production`, deploy.
- Staging finds a bug: fix it in a new PR, which gets a new version. Skipped
  versions in production are normal.
- Urgent fix while the client is reviewing: branch from the production tag, commit,
  tag by hand (`v1.4.1`), push the tag, go through staging, then bring the fix into
  `main`. If that number is taken, use the next free one.

**`kubernetes.md`** builds up `deployment.yaml` part by part: names and labels,
image, settings, Vault, security, probes, resources. It has a table of what changes
per environment (registry, version, Vault role and path, hosts, replicas), how to
apply and roll back, and pinning by digest as a stricter option.

**`website-settings.md`** covers sites that bake their API URL in at build time.
At startup the container writes `config.js` from `API_URL`, the page loads it before
the app, and it is not cached. The container fails to start if `API_URL` is missing.
Local development keeps using the build tool's own variable. Until a site does this,
**it must not use the production copy**: production would call the staging API.

## Kubernetes templates

All of them run as non-root, drop all capabilities, forbid privilege escalation, use
the default seccomp profile, and set CPU and memory requests and limits. The numbers
are starting points, and the docs say how to adjust them.

- **api:** Vault Agent writes the config file, using a short-lived token meant only
  for Vault. The app gets its path through `--config`. Readiness is a TCP check on
  the port, with an HTTP health check shown as the better choice once the app has one.
- **website:** `API_URL` as a plain value, HTTP readiness check on `/`, no Vault.
- **job and cronjob:** no port or readiness check. Vault runs only before the job
  (`agent-pre-populate-only`), because its sidecar would otherwise keep the job from
  finishing. Failed runs are not restarted endlessly, and scheduled runs do not
  overlap. The docs explain that a Job cannot be edited, so each run needs a new name.

Vault annotations are checked against its current docs while building.

## Tests

`tests/build.sh` uses throwaway git repos with fake `docker` and `curl` commands, so
nothing is built, pushed or downloaded. It covers:

- **Wrapper:** fresh download, offline with and without a saved copy, incomplete
  download, exact version, project folder with spaces.
- **Prompts:** separate settings per environment, old settings file, invalid answers,
  end of input at each question.
- **Local:** never pushes; allows uncommitted changes.
- **Staging:** every reason to stop, and the default version on an urgent-fix branch.
- **Production:** every row of the table, a digest that changes in the copy, and no
  staging.
- **Lookup errors:** login and network failures stop everything.

Before release, one real run against two local registries confirms the copy. CI
validates the templates with a Kubernetes schema checker.

## Rollout

1. Build this in one PR labeled `release:minor`, giving `v1.1.0` and moving `v1`.
2. Update the `docker-release-setup` skill to copy the wrapper and call the shared
   `auto-tag.yml` instead of carrying its own copies.
3. Move the API and job projects over, one PR each: wrapper in, script copy, its test
   and the local `auto-tag.yml` out.
4. Give the two websites startup settings, then move them over the same way.

This design covers step 1. Steps 2 to 4 follow as separate work.

If a bad script goes out under `v1`, point `v1` back as the README describes.
Projects can set an exact `SCRIPT_VERSION` in the meantime.

## Left to the builder

Exact message wording, how the script is split into functions, the marker text, the
starting resource numbers, and which schema checker CI uses.
