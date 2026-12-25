# Building images

`docker/bin/build.sh` asks where the image is for, then does the right thing:

| Environment | What happens |
|---|---|
| `local` | Builds what is in your folder, changes included, into your own Docker. Pushes nothing. |
| `staging` | Builds the current commit and pushes it as `staging-<commit>`. |
| `production` | Copies the image you tested on staging and gives it a version, such as `1.5.0`. |

Each project has a small file that downloads the shared script from this repo, so a
fix made here reaches every project. For when to run what, see the
[release flow](release-flow.md).

## Set up a project

You need Git, curl, Docker with buildx, and a `Dockerfile` in the project's root
folder.

1. Copy the small file into your project:

   ```sh
   mkdir -p docker/bin
   curl -fsSL -o docker/bin/build.sh \
     https://raw.githubusercontent.com/mssio/github-workflows/v1/templates/docker/build.sh
   chmod +x docker/bin/build.sh
   ```

2. Set `IMAGE_NAME` at the top of it.
3. Add these lines to both `.gitignore` and `.dockerignore`:

   ```
   docker/bin/.build.env
   docker/bin/.build-script-*
   ```

4. Log in to your registries once: `docker login registry.example.com`.
5. Commit `docker/bin/build.sh` and the ignore files.

If the project is a website with its API address built in, follow
[website settings](website-settings.md) before using `production`.

### Moving from an old copy of the script

Replace `docker/bin/build.sh` as above and delete `docker/bin/build_test.sh`. Keep
your `.build.env`: its registry and image name become the production values, and you
confirm them on the next run.

## Use it

Press Enter to accept what is in front of the question.

**Local**

```
$ docker/bin/build.sh
Using build script v1
Environment (local / staging / production): local
Image name: my-app. Correct? [Y/n]
Built my-app:local. Nothing was pushed.
```

**Staging**

```
Environment (local / staging / production): staging
Registry: staging-registry.example.com. Correct? [Y/n]
Image name: my-app. Correct? [Y/n]
Building develop at 0123456789ab as staging-0123456789ab
Pushed staging-registry.example.com/my-app:staging-0123456789ab
Digest: sha256:...
```

**Production**

```
Environment (local / staging / production): production
Registry: registry.example.com. Correct? [Y/n]
Image name: my-app. Correct? [Y/n]
Latest version: v1.5.0. Use it? [Y/n]
Copying staging-registry.example.com/my-app@sha256:...
Copied registry.example.com/my-app:1.5.0
Digest: sha256:...
```

The first time, it also asks for the staging registry if it does not know it. Leave
that empty if the project has no staging. It then offers to build for production.

The script does not deploy. Put the printed name in your
[`deployment.yaml`](kubernetes.md).

Answers are saved per environment in `docker/bin/.build.env`, on your computer only.
Passwords are not: `docker login` keeps those.

## What it guarantees

- **Production gets the tested image.** The script looks for the staging image built
  from exactly the same files as the version, copies it, and checks that both have the
  same digest.
- **A pushed image is never replaced.** If the tag exists, nothing is pushed. If your
  registry can make tags immutable, turn that on too: it also covers two people
  pushing at the same moment.
- **A pushed image matches its commit.** Uncommitted, untracked and unpushed work is
  refused.
- **A version is the one on GitHub.** An old or changed tag on your computer is refused.
  Without a connection to GitHub, the script warns you and uses the tag it has.

The script cannot see files that Git ignores. If your `Dockerfile` copies the whole
folder, an ignored file such as `.env` can end up in the image. List such files in
`.dockerignore`.

## When it stops

| Message | What to do |
|---|---|
| `These files are not committed` | Commit, ignore or remove them |
| `This commit is not on GitHub yet` | `git push` |
| `Could not check ...` | Read Docker's message. Usually `docker login`, a VPN or a wrong registry name |
| `This project has no versions yet` | Merge a PR into `main` with a release label |
| `There is no version ...` | Check `git tag`; versions are made when a PR is merged into `main` |
| `The tag ... is not on GitHub` or `not the same as on GitHub` | Your copy of the tag is old or was never pushed. The message says how to fix it |
| `The code of ... was never on staging` | See [below](#never-on-staging) |
| `... already exists, but it is not an image tested on staging` | Release a new version. The existing one stays as it is |
| `The copy differs from the tested image` | Do not deploy that version. Release a new one, and find out what changed it in the registry |
| `The current commit is not ...` | `git switch --detach v1.5.0`, then try again |
| `Could not download build script` | Check your connection and `SCRIPT_VERSION` |

### Never on staging

No staging image has the same files as this version. Usually one of these happened:

- `develop` got another commit between the staging check and the merge.
- A hotfix in `main` was not merged back into `develop`, so the release is a mix that
  nobody tested.
- Nobody built it for staging.

Test it now:

```sh
git switch --detach v1.5.0
docker/bin/build.sh   # staging, then deploy and check it there
docker/bin/build.sh   # production
git switch -
```

You can also answer `y` to build for production without testing. Do that only if the
project has no staging.

## Updates

`SCRIPT_VERSION` in `docker/bin/build.sh` decides which script runs:

| Value | Meaning |
|---|---|
| `v1` | Gets fixes automatically. You trust every release of this repo |
| `v1.2.0` | Stays the same until you change it |
| a full commit | Same, and nobody can move it. Read the changes before you update |

The script runs on your computer and can use your registry logins, so pick the last
one for projects that need more care.

A new release can take a few minutes to arrive. If GitHub cannot be reached, the last
downloaded copy is used, with a warning.
