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
| Both | A by default, B optional |

**Picked by the owner: A only.** Both was chosen first, then the token was dropped
to keep things simple. An optional `token` secret can be added later without
breaking callers. Until then, tags made here do not start `on: push: tags` or
`on: release` workflows; the README says so.

## Interface

- Trigger: `workflow_call`. No inputs, no secrets. It uses the calling repo's
  `GITHUB_TOKEN`.
- Outputs: `released` (always `true` or `false`) and `tag` (`v1.4.0`, or empty).
  A skipped job sets no outputs, so `released` is mapped with `|| 'false'`.
- The `merged == true` check is inside `auto-tag.yml`, as the job's `if`. Callers
  cannot forget it, and a PR closed without merging never releases.

Calling file:

```yaml
on:
  pull_request:
    types: [closed]
    branches: [main]

jobs:
  tag:
    permissions:
      contents: write
    uses: mssio/github-workflows/.github/workflows/auto-tag.yml@v1

  # Optional follow-up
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

A follow-up job must check out the tag, as above. A plain checkout may get a
different commit from the tagged one. The README says this next to the example.

The trigger is `pull_request` (owner's choice, 2026-12-22). `pull_request_target`
was used first so that merged fork PRs could be released too, but GitHub blocks it
in public repos by default, and it stopped the first release. With `pull_request`,
a merged fork PR has a read-only token: its run fails, and the change goes out with
the next labeled PR. `auto-tag.yml` works with either trigger, so a repo that needs
fork PRs can allow `pull_request_target` for itself.

Checkout inside `auto-tag.yml` sets no `ref` and fetches full history; the merge
commit is passed only to `git tag`. `actions/checkout` v7 refuses fork PRs under
`pull_request_target` when `ref` is the PR's merge commit. It skips that check
for a default checkout.

## Fixes to the original

| Problem | Fix |
|---|---|
| `v1.2.3-rc1` is picked as latest and breaks the math | Only strict `vX.Y.Z` tags without leading zeros count; this also ignores `v1` |
| Close merges compute the same tag | One job at a time per repo, with `queue: max`. Without that setting GitHub cancels all but the newest waiting job, silently losing releases |
| Re-running fails or tags twice | Reuse the tag made for this PR (its message has the PR number), or one put on the merge commit by hand, but not another PR's; create the release only if missing; still output `released=true`. If it has several, use the highest |
| A later PR's run can go first (queue order is not merge order), or an old failed run is re-run | If a later version already contains this PR with a big enough bump, succeed with `released=false`. If its bump was too small, release the bigger one from that newer commit and warn. Never tag the older commit |
| A late release takes over "Latest" | Mark a release as latest only if it is the highest version; take its notes from the last version without this PR |
| Dependabot labels its own PRs `major`, `minor` or `patch` | On its PRs only `release:` labels count |
| A failed command inside a pipe goes unnoticed | `set -euo pipefail` |

If someone pushes the computed tag by hand mid-run, the job fails visibly. A
re-run then follows the table, or picks the next number if the tag is on an
unrelated commit.

## This repo's own releases (builder's proposal)

`release.yml` calls the local `auto-tag.yml`, then moves the major tag so callers
get fixes. It also serves as the live example of a follow-up job.

- The major tag comes from the released version: `v1.3.0` moves `v1`, `v2.0.0`
  moves `v2` and leaves `v1` alone. Breaking changes are therefore opt-in.
- It points at the highest `vN.Y.Z` tag of that major, looked up when the job
  runs, not at the returned tag. Re-running an old release cannot move it back.
- The move job has its own concurrency group with `queue: max`.

The first release is `v1.0.0`, from a PR labeled `release:major`.

## Testing

- **Already confirmed** in a throwaway private repo (2026-12-22): the built-in
  `GITHUB_TOKEN` can tag, release and move `v1` on commits that change
  `.github/workflows`, with the repo's default token permission set to read-only;
  three PRs merged within seconds were all released, in order, with `queue: max`
  in the called workflow; a PR closed without merging released nothing and
  returned `released=false`.
- A test script extracts the shell from `auto-tag.yml` and `release.yml` and runs
  it against throwaway git repos with a fake `gh`:
  - each bump level, no label, mixed labels, first release
  - pre-release tags present, `v1` present, `v1.10.0` vs `v1.9.0`
  - re-run after the tag, re-run after the release, several tags on one commit
  - a later PR released first: covered, or too small a bump; shared merge commits
  - a late release does not become the latest; Dependabot's own labels
  - major tag: re-running an old release does not move it back; `v2.0.0` leaves
    `v1` alone
- The script tests cannot see job conditions or checkout settings, so they also
  assert the `merged == true` check, the `'false'` default, a checkout without
  `ref`, the steps' `env` and `if`, and the outputs. The throwaway repo covered a PR closed
  without merging.
- `actionlint` and `shellcheck`, run through Docker locally and in CI on PRs.
  `actionlint` v1.7.12 does not know `queue`, so ignore only that message, with a
  note to remove it once supported. Do not drop `queue: max` to satisfy it.
- End to end: merging this work releases `v1.0.0` and creates `v1` here.
- The throwaway repo was private, so it missed that GitHub blocks
  `pull_request_target` in public repos. Try trigger changes in a public repo.
- Not tested live: a merged fork PR, which needs a second account.

## Left to the builder

Shell structure, test layout, README wording, and the pinned action versions
(use the current `actions/checkout` major, not `v4`).
