# GitHub Workflows

What my repositories share to get from a merged PR to a running app. Each repo adds a
small file that uses the shared one, so a fix made here reaches all of them.

| Part | What it does |
|---|---|
| [auto-tag](#auto-tag) | Creates a version when a PR is merged |
| [Build script](#build-script) | Builds the Docker image and moves it from staging to production |
| [Kubernetes templates](#kubernetes) | Run the image |

Use only the parts you need. auto-tag works on its own, and with any branches.

## auto-tag

When you merge a PR with a release label, this creates the next version tag and
a GitHub Release with generated notes.

| Label on the PR | `v1.2.3` becomes |
|---|---|
| `release:major` | `v2.0.0` |
| `release:minor` | `v1.3.0` |
| `release:patch` | `v1.2.4` |
| none of these | no release |

`major`, `minor` and `patch` work too, except on Dependabot PRs: Dependabot adds
those itself to describe the dependency. If a PR has several, the biggest wins. A
repo without versions starts from `v0.0.0`. Only tags like `v1.2.3` count, so
`v1` and `v1.2.3-rc1` are ignored.

Add the label before merging. Adding it afterwards does nothing, and neither does
re-running; put the label on the next PR instead.

### Set up a repo

1. Create the labels:

   ```sh
   gh label create release:major -c B60205 -d "Bump major version on merge"
   gh label create release:minor -c FBCA04 -d "Bump minor version on merge"
   gh label create release:patch -c 0E8A16 -d "Bump patch version on merge"
   ```

2. Add `.github/workflows/release.yml`. If you release from another branch,
   change `branches`, or nothing will run. With `develop` and `main`, keep `main`, also
   if `develop` is the default branch:

   ```yaml
   name: Release

   on:
     pull_request:
       types: [closed]
       branches: [main]

   jobs:
     tag:
       permissions:
         contents: write
       uses: mssio/github-workflows/.github/workflows/auto-tag.yml@v1
   ```

No secrets are needed.

**PRs from forks:** GitHub gives them a read-only token, so their run fails after
the merge and makes no release. The change goes out with your next labeled PR; use
the bigger of the two labels there. If a repo gets many of these, use
`pull_request_target` instead of `pull_request`. It also works with this workflow,
but GitHub blocks it in public repos until you
[allow it](https://docs.github.com/en/actions/reference/security/securely-using-pull_request_target).

### Do something after a release

Add a job to the same file, under `jobs:`:

```yaml
  publish:
    needs: tag
    if: needs.tag.outputs.released == 'true'
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@v7
        with:
          ref: ${{ needs.tag.outputs.tag }}
      - run: echo "Build and publish ${{ needs.tag.outputs.tag }} here"
```

- **Keep the `ref` line.** Without it, the job may build a different commit from
  the one that was tagged.
- **Use a job like this, not a separate workflow.** GitHub does not start
  `on: push: tags` or `on: release` workflows for tags made here.

| Output | Value |
|---|---|
| `released` | `true` if this run released a version, otherwise `false` |
| `tag` | The version, such as `v1.4.0`, or empty |

### If a run fails

Re-run it. It continues where it stopped and does not create a second version.

### If two PRs are merged at almost the same time

Each PR is released once, but the later one may go first, and its release then
contains both changes.

- **Its version is big enough for both:** the other run does nothing.
- **It is too small**, such as `v1.2.4` when the other PR was `release:major`: the
  same code is released again as `v2.0.0`, with a warning. `v1.2.4` stays, so tell
  people to skip it or delete it.

## Build script

One command asks for the environment and does the rest: `local` builds for your own
Docker, `staging` pushes the current commit, and `production` copies the image you
tested on staging.

- [Set up and use it](docs/build-script.md)
- [Which branch to use when, from feature to production](docs/release-flow.md)

## Kubernetes

- [Writing `deployment.yaml`](docs/kubernetes.md), with [templates](templates/k8s) for
  an API, a website, a job and a scheduled job
- [Letting a website read its API address at startup](docs/website-settings.md), so one
  image works everywhere

## Which version to use

- `@v1` gets fixes automatically. Breaking changes go to `@v2`.
- `@v1.0.0` never changes.
- A full commit never changes either, and nobody can move it.

All parts share one version number. These changes are breaking and go to `v2`:

- auto-tag's labels, outputs or permissions
- the names that a project's `docker/bin/build.sh` passes to the build script
- the saved build settings, if old files would stop working
- the format of image tags

A `v2` may be caused by one part only. If you do not use that part, nothing changes for
you except the number.

## Working on this repo

```sh
bash tests/run.sh      # the workflows
bash tests/build.sh    # the build script
actionlint
shellcheck tests/run.sh tests/build.sh docker/build.sh templates/docker/build.sh
kubeconform -strict -summary -kubernetes-version 1.34.0 templates/k8s
```

Both test scripts take part names, such as `bash tests/build.sh staging`. This repo is
public: use placeholders such as `registry.example.com`.

This repo releases itself in the same way: label the PR before merging it.

If a breaking change goes out under `v1` by mistake, every repo using `@v1` gets
it. Release it as `release:major`, unless that already happened, then point `v1`
back at the last good version:

```sh
git fetch --tags --force
git tag --force v1 'v1.2.3^{commit}'
git push --force origin refs/tags/v1
```
