# GitHub Workflows

Workflows shared by my repositories. Each repo adds a small file that calls the
shared one, so a fix made here reaches all of them.

## auto-tag

When you merge a PR with a release label, this creates the next version tag and
a GitHub Release with generated notes.

| Label on the PR | `v1.2.3` becomes |
|---|---|
| `release:major` | `v2.0.0` |
| `release:minor` | `v1.3.0` |
| `release:patch` | `v1.2.4` |
| none of these | no release |

`major`, `minor` and `patch` work too. If a PR has several, the biggest wins. A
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

2. Add `.github/workflows/release.yml`. If your default branch is not `main`,
   change that line, or nothing will run:

   ```yaml
   name: Release

   on:
     pull_request_target:
       types: [closed]
       branches: [main]

   jobs:
     tag:
       permissions:
         contents: write
       uses: mssio/github-workflows/.github/workflows/auto-tag.yml@v1
   ```

No secrets are needed. Keep `pull_request_target`: with `pull_request`, merged
PRs from forks cannot create tags.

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

- **Keep the `ref` line.** Without it, checkout gets the newest commit on the
  default branch, which may already include a later PR.
- **Use a job like this, not a separate workflow.** GitHub does not start
  `on: push: tags` or `on: release` workflows for tags made here.

| Output | Value |
|---|---|
| `released` | `true` if the PR has a release, otherwise `false` |
| `tag` | The version, such as `v1.4.0`, or empty |

### If a run fails

Re-run it. It continues where it stopped and does not create a second version.

If the error says the PR is already included in a later version, that release
already contains the change. Its number may be too small, though: a breaking
change could have gone out as `v1.2.4`. If so, put the bigger label on your next
PR.

### Which version to use

- `@v1` gets fixes automatically. Breaking changes go to `@v2`.
- `@v1.0.0` never changes.

## Working on this repo

```sh
bash tests/run.sh
actionlint
shellcheck tests/run.sh
```

This repo releases itself in the same way: label the PR before merging it.

If a breaking change goes out under `v1` by mistake, every repo using `@v1` gets
it. Revert it in a `release:patch` PR first, then release it again as
`release:major`.
