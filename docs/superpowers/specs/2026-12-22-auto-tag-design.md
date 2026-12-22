# Reusable auto-tag workflow: design

Size: small change (one workflow, its tests, and docs).

## Intent

`mssio/github-workflows` holds workflows that all of the owner's repos call, so
a fix made here reaches every repo. The first one, `auto-tag.yml`, creates the
next `vX.Y.Z` tag and a GitHub Release when a labeled PR is merged. What happens
after a release differs per repo, so the calling repo decides that.

## Goals

- Callable as `mssio/github-workflows/.github/workflows/auto-tag.yml@v1`.
- Same label rules as the original: `release:major|minor|patch`, or the bare
  `major|minor|patch`; case-insensitive; the highest one wins; no match means
  no release.
- Works with no setup beyond a calling file and the labels.

## Non-goals

- Publishing, deploying or building anything.
- Pre-release versions, changelog files, custom tag prefixes, configurable
  labels. Add an input when a repo needs one.
- Changing the `docker-release-setup` skill (a possible follow-up).

## Approaches

| Way | Trade-off |
|---|---|
| A. Return the tag as an output | No secrets; the follow-up job lives in the calling file |
| B. Accept a stronger token | Existing `on: push: tags` / `on: release` workflows run; needs a secret per repo |
| **Both (picked by the owner)** | A by default, B optional; costs one optional secret |

## Interface

- Trigger: `workflow_call`. No inputs.
- Optional secret `token`; falls back to the calling repo's `GITHUB_TOKEN`.
- Outputs: `released` (`true`/`false`) and `tag` (`v1.4.0`, or empty).

Calling file:

```yaml
on:
  pull_request_target:
    types: [closed]
    branches: [main]

jobs:
  tag:
    permissions:
      contents: write
    uses: mssio/github-workflows/.github/workflows/auto-tag.yml@v1
    # secrets:
    #   token: ${{ secrets.RELEASE_TOKEN }}
```

`pull_request_target` instead of `pull_request`: with `pull_request`, merged
fork PRs get a read-only token and no secrets, so tagging would fail. It is safe
here because the job runs only after a merge and never runs code from the repo.

## Fixes to the original

| Problem | Fix |
|---|---|
| `v1.2.3-rc1` is picked as latest and breaks the math | Only strict `vX.Y.Z` tags without leading zeros count; this also ignores `v1` |
| Close merges compute the same tag | One job at a time per repo, with `queue: max`. Without that setting GitHub cancels all but the newest waiting job, silently losing releases |
| Re-running fails or tags twice | If the merge commit already has a `vX.Y.Z` tag, reuse it; create the release only if missing; still output `released=true` |
| Fork PRs cannot tag | `pull_request_target` in the calling file |
| A failed command inside a pipe goes unnoticed | `set -euo pipefail` |

If someone pushes the same tag by hand mid-run, the job fails visibly and a
re-run picks the next number.

## This repo's own releases (builder's proposal)

`release.yml` calls the local `auto-tag.yml`, then moves the `v1` tag to the new
release so callers get fixes. It also serves as the live example of approach A.
The first release is `v1.0.0`, from a PR labeled `release:major`.

## Testing

- A test script extracts the shell from `auto-tag.yml` and runs it against
  throwaway git repos with a fake `gh`: each bump level, no label, mixed labels,
  first release, pre-release tags present, `v1.10.0` vs `v1.9.0`, re-run after
  the tag, and re-run after the release.
- `actionlint` and `shellcheck`, run through Docker locally and in CI on PRs.
- End to end: merging this work releases `v1.0.0` here. This also confirms that
  `GITHUB_TOKEN` may tag a commit that changes workflow files, and that
  `queue: max` is accepted in a called workflow.

## Left to the builder

Shell structure, test layout, README wording, and the pinned action versions
(use the current `actions/checkout` major, not `v4`).
