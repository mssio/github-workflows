# From feature to production

```
feature/x ── staging-<commit> ── client approves ─┐
develop ──────────────────────────────────────────┴─ staging-<commit> ─┐
main ──────────────────────────────────────────────────────────────────┴─ v1.5.0 → production
```

| Branch | Starts from | Image | Merges into |
|---|---|---|---|
| `feature/*` | `develop` | `staging-<commit>` | `develop`, once approved |
| `develop` | | `staging-<commit>` | `main`, with a release label |
| `release/*` (optional) | `develop` | `staging-<commit>` | `main`, then `main` into `develop` |
| `hotfix/*` | `main` | `staging-<commit>` | `main`, then `main` into `develop` |
| `main` | | `1.5.0`, copied from staging | |

`main` holds only approved releases, and only `main` gets version numbers.

## Set up once

1. Set up [auto-tag](../README.md#auto-tag), with `branches: [main]`, and the
   [build script](build-script.md).
2. Create `develop` and make it the default branch, so new PRs go there:

   ```sh
   git switch -c develop main
   git push -u origin develop
   gh repo edit --default-branch develop
   ```

3. Allow merge commits in the repo's settings on GitHub.

## Rules

- **Use release labels only on PRs into `main`.**
- **Merge into `main` with a merge commit, not a squash.** Otherwise the branches
  drift apart and conflict later.
- **Do not add commits between the staging check and the merge into `main`.** The
  files would differ from the tested image, and production would refuse it.

## A feature

1. Branch and work:

   ```sh
   git switch develop && git pull
   git switch -c feature/x
   ```

2. Try it with `docker/bin/build.sh` and `local`.
3. Commit, push, and run it again with `staging`. Deploy the printed image to staging
   and let the client review it.
4. Once approved, merge a PR into `develop`, without a release label.

Work the client has not approved stays off `develop`, so it does not hold up anything
else. Staging shows one build at a time: deploying another branch replaces this one.

## A release

1. Build `develop` for staging, and check everything together:

   ```sh
   git switch develop && git pull
   docker/bin/build.sh   # staging
   ```

   Do this even if each feature was approved. This is the image that goes to
   production.

2. Open a PR from `develop` into `main` with `release:major`, `release:minor` or
   `release:patch`, and merge it. That creates the version, such as `v1.5.0`:

   ```sh
   gh pr create --base main --head develop --title "Release" --body "" --label release:minor
   ```

3. When the Release workflow is done, copy the image and deploy it:

   ```sh
   docker/bin/build.sh   # production
   ```

If the check finds a bug, fix it in a new PR into `develop` and start again at step 1.

## A release branch, when develop cannot wait

Usually you do not need one. Use it when the final check takes days and new work must
keep joining `develop`:

1. `git switch -c release/1.5.0 develop && git push -u origin release/1.5.0`
2. Build it for staging. Commit only fixes to it, and build and check again after each.
3. Open the PR into `main` from this branch, with a release label. Continue as in a
   normal release.
4. [Merge `main` back into `develop`](#merge-main-back-into-develop).

It contains everything that was in `develop`, so it cannot leave out a feature.

## A hotfix

Use this when production needs a fix now and `develop` is not ready:

1. Start from what production runs:

   ```sh
   git switch main && git pull
   git switch -c hotfix/x
   ```

2. Fix it, commit, push, build it for `staging` and check it.
3. Merge a PR into `main` with `release:patch`.
4. Run the script for `production` and deploy.
5. [Merge `main` back into `develop`](#merge-main-back-into-develop). If you forget,
   the bug can return, and the next release will not match any tested image.

## Merge main back into develop

```sh
git switch develop && git pull
git fetch origin
git merge origin/main
git push
```

If `develop` is protected, open a PR from `main` into `develop` instead, without a
release label. Build `develop` for staging again before its next release.
