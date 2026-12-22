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
- Optional secret `token`; falls back to the calling repo's `GITHUB_TOKEN`. It is
  used for both the tag push (through checkout) and the release.
- Outputs: `released` (always `true` or `false`) and `tag` (`v1.4.0`, or empty).
  A skipped job sets no outputs, so `released` is mapped with `|| 'false'`.
- The `merged == true` check is inside `auto-tag.yml`, as the job's `if`. Callers
  cannot forget it, and a PR closed without merging never releases.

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

  # Optional follow-up (approach A)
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
      - run: echo "build ${{ needs.tag.outputs.tag }}"
```

A follow-up job must check out the tag, as above. A plain checkout gets the
newest commit on the default branch, which may include a later PR. The README
says this next to the example.

`pull_request_target` instead of `pull_request`: with `pull_request`, merged
fork PRs get a read-only token and no secrets, so tagging would fail. It is safe
here because the job runs only after a merge and `auto-tag.yml` never runs code
from the repo.

Checkout inside `auto-tag.yml` sets no `ref` and fetches full history; the merge
commit is passed only to `git tag`. `actions/checkout` v7 refuses fork PRs under
`pull_request_target` when `ref` is the PR's merge commit. It skips that check
for a default checkout.

## Fixes to the original

| Problem | Fix |
|---|---|
| `v1.2.3-rc1` is picked as latest and breaks the math | Only strict `vX.Y.Z` tags without leading zeros count; this also ignores `v1` |
| Close merges compute the same tag | One job at a time per repo, with `queue: max`. Without that setting GitHub cancels all but the newest waiting job, silently losing releases |
| Re-running fails or tags twice | If the merge commit already has a `vX.Y.Z` tag, reuse it; create the release only if missing; still output `released=true`. If it has several, use the highest |
| Re-running an old failed run gives old code the newest version | If a `vX.Y.Z` tag already exists on a later commit that contains this merge commit, fail and name that tag: the change is already released |
| Fork PRs cannot tag | `pull_request_target` in the calling file |
| A failed command inside a pipe goes unnoticed | `set -euo pipefail` |

If someone pushes the computed tag by hand mid-run, the job fails visibly. A
re-run then follows the table: it reuses the tag if it is on this merge commit,
fails if it is on a later one, and otherwise picks the next number.

## This repo's own releases (builder's proposal)

`release.yml` calls the local `auto-tag.yml`, then moves the major tag so callers
get fixes. It also serves as the live example of approach A.

- The major tag comes from the released version: `v1.3.0` moves `v1`, `v2.0.0`
  moves `v2` and leaves `v1` alone. Breaking changes are therefore opt-in.
- It points at the highest `vN.Y.Z` tag of that major, looked up when the job
  runs, not at the returned tag. Re-running an old release cannot move it back.
- The move job has its own concurrency group with `queue: max`.

The first release is `v1.0.0`, from a PR labeled `release:major`.

## Testing

- **First, before building:** in a throwaway private repo, confirm that
  `GITHUB_TOKEN` can tag, release and move a tag on a commit that changes
  `.github/workflows`, and that `queue: max` works in a called workflow. GitHub's
  docs do not settle the first point. If it is refused, such PRs need the optional
  `token` with workflow permission; the README says so and this repo uses one.
  Creating the repo needs the owner's OK.
- A test script extracts the shell from `auto-tag.yml` and `release.yml` and runs
  it against throwaway git repos with a fake `gh`:
  - each bump level, no label, mixed labels, first release
  - pre-release tags present, `v1` present, `v1.10.0` vs `v1.9.0`
  - re-run after the tag, re-run after the release, several tags on one commit
  - a later commit already released: fails, creates nothing
  - major tag: re-running an old release does not move it back; `v2.0.0` leaves
    `v1` alone
- The script tests cannot see job conditions or checkout settings, so they also
  assert that `auto-tag.yml` has the `merged == true` check, the `'false'`
  default, and a checkout without `ref`. The throwaway repo covers a PR closed
  without merging.
- `actionlint` and `shellcheck`, run through Docker locally and in CI on PRs.
  `actionlint` v1.7.12 does not know `queue`, so ignore only that message, with a
  note to remove it once supported. Do not drop `queue: max` to satisfy it.
- End to end: merging this work releases `v1.0.0` and creates `v1` here.
- Not tested live: a merged fork PR, which needs a second account.

## Left to the builder

Shell structure, test layout, README wording, and the pinned action versions
(use the current `actions/checkout` major, not `v4`).
