# Release

Commits written as [Conventional Commits](https://www.conventionalcommits.org) decide the version number and write
the changelog, one merge of a pull request is the decision "release now", and GitHub Actions builds the app and
attaches it to the release. Nobody types a version number, a tag or a changelog by hand.

```
commits on main ──> release-please keeps PR "chore(main): release x.y.z" up to date
                                         │
                                  you merge the PR
                                         │
                     tag vx.y.z + GitHub release with the notes
                                         │
              job "build": mac app (.dmg + .zip) attached to the release
```

## Files

| file | role |
| --- | --- |
| `.github/workflows/release.yml` | job `release-please` (pull request, tag, release) and job `build` (app files) |
| `.github/workflows/ci.yml` | tests + build on other branches and on pull requests, releases nothing. Not started for the release pull request |
| `release-please-config.json` | what is released: release type `simple`, tags `vx.y.z` |
| `.release-please-manifest.json` | the last released version, release-please counts from it |
| `version.txt` | the version, the only file with it. `scripts/build-app.sh` reads it |
| `CHANGELOG.md` | one section per release, the same text as the notes of the GitHub release |
| `scripts/build-app.sh` | builds and signs `dist/LaunchKit.app` |
| `scripts/package-app.sh` | packs it into `dist/LaunchKit-x.y.z-arm64.dmg` and `.zip` |

Only release-please changes `version.txt`, the manifest and `CHANGELOG.md`.

No Xcode project, no certificates, no secrets, no manual `git tag`.

## Commit message = version bump

| commit | bump | in the changelog |
| --- | --- | --- |
| `feat(scope): ...` | minor | "Features" |
| `fix(scope): ...`, `perf(scope): ...` | patch | "Bug Fixes" / "Performance Improvements" |
| any type with `!` + footer `BREAKING CHANGE: ...` | major | "⚠ BREAKING CHANGES" |
| `docs`, `refactor`, `test`, `chore`, `ci`, `build`, `style` | none | not listed |

The biggest bump since the last release wins. The subject of a `feat` or `fix` is read by users of the app, so write
it as a sentence about the app, not about the code.

## What happens, step by step

1. **Push to `main`.** Workflow `release` starts, job `release-please` runs.
2. **Release pull request.** release-please takes the commits on `main` after the last release tag and opens, or
   updates (there is at most one), the pull request **"chore(main): release x.y.z"**. It changes `version.txt`,
   `.release-please-manifest.json` and `CHANGELOG.md`. Every next push to `main` rewrites it. Nothing is released
   yet, job `build` is skipped. Only commits without a bump since the last release: no pull request at all.
3. **Merge of the pull request = the release.** The only manual step.
4. **Tag and GitHub release.** The merge is a push to `main`, so the workflow runs again: release-please creates
   the tag `vx.y.z` and the GitHub release with the notes.
5. **Build.** Job `build` (only when a release was created) runs on `macos-26`:

   | step | command |
   | --- | --- |
   | tests | `/bin/bash scripts/test-ci.sh` (unit tests; the launchd integration tests run only locally, `xx test`) |
   | build the app | `RELEASE=true /bin/bash scripts/build-app.sh` |
   | package the app | `/bin/bash scripts/package-app.sh` |
   | attach to the release | `gh release upload vx.y.z dist/*.dmg dist/*.zip --clobber` |

6. **Done.** The release has `LaunchKit-x.y.z-arm64.dmg` and `LaunchKit-x.y.z-arm64.zip`,
   [releases/latest](https://github.com/stopsopa/LaunchKit/releases/latest) points to it.

## The version inside the app

`scripts/build-app.sh` writes `version.txt` into `Info.plist` of the app (`CFBundleShortVersionString`). The label
in the bottom right corner of the window, also printed by `launchkit --version`, depends on who built it:

| build | label |
| --- | --- |
| job `build` of a release (`RELEASE=true`) | `v0.2.0` |
| any other: `xx run`, `xx dev`, `xx package`, workflow `ci` | first 5 characters of the commit hash, e.g. `391b6` |
| outside of git | `dev` |

So an app showing a version is exactly the released one, and an app showing a hash may contain changes which
are not released.

## Everyday use

```sh
# is there something to release?
gh pr list --search "chore(main): release"

# release it
gh pr merge <number> --merge

# watch the build, then see the files
gh run watch
gh release view --web
```

Then `git pull`, because `main` has two new commits (the release commit of the bot and the merge commit),
otherwise the next push is rejected.

If job `build` fails, the release exists but has no files. Failed for a reason outside of the code: re-run the
job (`gh run rerun <id> --failed`), it builds the same commit. Failed because of the code: fix it on `main` and
release the fix as the next patch version.

To try the packaging locally: `xx package` (the same two files in `dist/`, with the hash as the label).

## Install a released version

Download the `.dmg` from the release, drag LaunchKit to Applications, then:

```sh
xattr -cr "/Applications/LaunchKit.app"
sudo ln -sf "/Applications/LaunchKit.app/Contents/Resources/launchkit" /usr/local/bin/launchkit   # optional: the CLI
```

Updating the app changes nothing in launchd: `~/.launchkit/config.yaml` and the generated plists stay, the
services keep running.

## One-time setup of the repository

**Settings > Actions > General > Workflow permissions**: tick **Allow GitHub Actions to create and approve pull
requests**, or:

```sh
gh api -X PUT repos/stopsopa/LaunchKit/actions/permissions/workflow \
  -f default_workflow_permissions=read -F can_approve_pull_request_reviews=true
```

Without it the first run of job `release-please` fails with "GitHub Actions is not permitted to create or approve
pull requests"; the failed run prints this instruction in its summary. After switching it on, re-run the job.
**Not done yet for `stopsopa/LaunchKit`**: do it before or after the first push to `main`.

The workflow asks for `contents: write` and `pull-requests: write`, the default `GITHUB_TOKEN` is enough.

## Signing

Released files are ad-hoc signed and not notarized: after downloading macOS refuses to open the app until
`xattr -cr "/Applications/LaunchKit.app"`.

It matters less here than for most apps. The services are started by launchd from the plists, with the programs
named in your config (`/bin/bash`, `node`...), not by LaunchKit, so macOS privacy permissions of your scripts
are not tied to the signature of this app.

A local build with `scripts/build-app.sh` uses the first code signing certificate of your keychain.

Not set up: signing releases with a certificate. It would need the certificate in the secrets of the repository,
a step importing it into a keychain of the runner, and its name passed to `scripts/build-app.sh` as `SIGN_IDENTITY`.

## Good to know

- Force a version: a commit with the footer `Release-As: 1.0.0`.
- Wrong line in the changelog before the release: a lasting fix is a correct commit message, edits of
  `CHANGELOG.md` in the release pull request are overwritten by the next push to `main`.
- Below `1.0.0` the rules stay the same here: a `feat` is a minor bump.
- No checks run on the release pull request, on purpose. It is opened by GitHub Actions, and GitHub holds
  workflows of such pull requests with "This workflow is awaiting approval from a maintainer" after every
  update. `ci.yml` therefore skips pull requests which change only `CHANGELOG.md`, `version.txt` and the manifest.
  The code is tested by job `build` after the merge.
- Tags live on `main`. The release branch exists only as long as its pull request is open.
