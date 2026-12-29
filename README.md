# update-package-manager

English | [日本語](README.ja.md)

A GitHub Action that updates the `packageManager` field in `package.json` to the latest release, with vulnerability awareness and an optional release cooldown.

- Supports npm, pnpm, Yarn and Bun
- Uses new releases right away, or after a cooldown that the first release with a vulnerability fix skips
- Lists the vulnerabilities an update fixes
- Updates the hash, such as `+sha512.…`, when there is one
- Tells whether the update is major, minor or patch, like Dependabot
- Runs on Linux runners with only `bash`, `curl`, `jq` and common command-line tools

To update `.node-version` in the same way, see [update-node-version](https://github.com/p-chan/update-node-version).

## Usage

```yaml
name: Update package manager

on:
  schedule:
    - cron: "0 0 * * *"
  workflow_dispatch:

permissions:
  contents: write
  pull-requests: write

jobs:
  update:
    if: github.ref == 'refs/heads/main' # Replace main with your default branch
    runs-on: ubuntu-latest
    strategy:
      fail-fast: false
      matrix:
        include:
          - update-types: minor, patch
            branch: update-package-manager
          - update-types: major
            branch: update-package-manager-major
    steps:
      - uses: actions/checkout@v7
      - id: update
        uses: p-chan/update-package-manager@v0
        with:
          update-types: ${{ matrix.update-types }}
          pull-request-branch: ${{ matrix.branch }}
      # For pnpm 12 and later, add the steps in "pnpm 12 and later" here.
      - uses: peter-evans/create-pull-request@v8
        with:
          branch: ${{ matrix.branch }}
          delete-branch: true
          title: ${{ steps.update.outputs.title }}
          commit-message: ${{ steps.update.outputs.title }}
          body: ${{ steps.update.outputs.body }}
          labels: ${{ steps.update.outputs.security == 'true' && 'security' || '' }}
```

The matrix opens one pull request for updates within the current major version, and another for major updates. Keep them in separate jobs, not in steps of one job, because both update the same file. To get every update in one pull request instead, remove `strategy` and `update-types`, and replace `${{ matrix.branch }}` with a branch name such as `update-package-manager`.

The `if` condition skips manual runs on other branches, which would otherwise overwrite or delete the branch of the open pull request. `peter-evans/create-pull-request` runs even when nothing is updated, to close a pull request that is no longer needed.

> [!NOTE]
> To create pull requests with `GITHUB_TOKEN`, enable "Allow GitHub Actions to create and approve pull requests" in the repository or organization settings under Actions > General.
>
> Workflow runs for pull requests created with `GITHUB_TOKEN` need approval before they start. To run your CI on them without approval, pass a GitHub App token or a personal access token to `peter-evans/create-pull-request`.

### pnpm 12 and later

pnpm 12 also records its own version in `pnpm-lock.yaml`. When only `package.json` is updated, `pnpm install --frozen-lockfile` fails with `ERR_PNPM_FROZEN_LOCKFILE_WITH_OUTDATED_LOCKFILE`. Update the lockfile before creating the pull request:

```yaml
      - if: steps.update.outputs.updated == 'true'
        uses: pnpm/action-setup@v6
      - if: steps.update.outputs.updated == 'true'
        run: pnpm install --lockfile-only
```

### Yarn with `yarnPath`

When `.yarnrc.yml` has `yarnPath`, Yarn runs that file instead of the version in `packageManager`. This action does not update it. Remove `yarnPath` and use Corepack, or run `yarn set version` yourself.

## Inputs

| Name | Default | Description |
| --- | --- | --- |
| `path` | `package.json` | Path to the `package.json` file. |
| `update-types` | `major, minor, patch` | The types of update to apply, separated by commas. The newest release of these types is used, and newer releases of other types are skipped. Set `minor, patch` to stay on the current major version. |
| `cooldown` | `0` | Days after its release date (UTC) before a release is used, from 0 to 9999. The first release that fixes a known vulnerability is used without waiting. See [Cooldown](#cooldown). |
| `pull-request-branch` | | The branch of the pull request, the same as the one passed to `peter-evans/create-pull-request`. When set, a version whose pull request was closed without merging is skipped. See [Closed pull requests](#closed-pull-requests). |
| `token` | `${{ github.token }}` | The token to read the GitHub Advisory Database, and the pull requests on `pull-request-branch`. The latter needs `pull-requests: read`. |

## Outputs

| Name | Description |
| --- | --- |
| `updated` | Whether the file was updated (`true` or `false`). |
| `package-manager` | The name of the package manager (`npm`, `pnpm`, `yarn` or `bun`). |
| `current-version` | The version before the update, without a hash. |
| `new-version` | The version after the update, without a hash. The same as `current-version` when not updated. |
| `update-type` | The part of the version that changed (`major`, `minor` or `patch`). Empty when not updated. |
| `security` | Whether the update fixes a known vulnerability (`true` or `false`). |
| `cves` | A JSON array of the vulnerabilities the update fixes, each with `ids`, `severity`, `description` and `url`. |
| `title` | A pull request title for the update in the style of Dependabot, such as `chore(deps): bump pnpm from 11.9.0 to 11.29.1`. When `security` is `true`, `[security] ` follows the colon. Empty when not updated. |
| `body` | A pull request body in Markdown, with links to the releases and the fixed vulnerabilities. Empty when not updated. |

## How it works

### Which version is used

The newest release up to the `latest` tag of the npm registry is used. Releases that are not promoted to `latest` yet, pre-releases and deprecated releases are ignored, and the version is never downgraded.

- For an older major version, a tag such as `latest-11` is the limit when there is one. pnpm has these tags.
- When the current major version is newer than `latest`, the action updates within it.
- Yarn 2 and later are published as [`@yarnpkg/cli-dist`](https://www.npmjs.com/package/@yarnpkg/cli-dist), and its `latest` tag is used. A major update from Yarn 1.x moves to that version, which needs a [migration](https://yarnpkg.com/migration/guide). To stay on 1.x, set `update-types: minor, patch`.

### Cooldown

By default, a release is used as soon as it is available. With `cooldown`, a release is used only once that many days have passed since its release date in UTC. Set it if you merge the pull requests automatically, to avoid releases that turn out to be broken or malicious.

The first release that fixes a known vulnerability of the current version skips the cooldown. Releases after it wait as usual, and so do releases when the advisory does not say which version has the fix.

### Closed pull requests

When `pull-request-branch` is set, closing a pull request without merging skips the version it proposed, like Dependabot does. A newer version is proposed again, in a new pull request, and an older version is not used instead.

- The version is read from a hidden comment that the action adds to the pull request body.
- Merged pull requests, and those that `peter-evans/create-pull-request` closed by deleting their branch, are not counted. The latter are the ones whose branch was deleted by the same account within 5 seconds of the closing.
- To get a skipped version after all, restore the branch of the pull request and reopen it.
- If the pull requests cannot be read, the action prints a warning and updates as usual.

### Hash

When the value has a hash, such as `pnpm@11.9.0+sha512.…`, it is replaced with the SHA-512 hash of the new version, which [Corepack](https://github.com/nodejs/corepack) checks. Other algorithms are replaced with SHA-512 too. When there is no hash, none is added.

A hash is not supported for Bun, because Corepack does not support Bun.

### File format

`packageManager` must have a full version, `major.minor.patch`, optionally followed by a hash. Ranges, tags, pre-releases and URLs make the action fail. Only the value is replaced, and the rest of the file is kept as it is.

`devEngines.packageManager` is not supported.

### Data sources

| Data | Source |
| --- | --- |
| Releases | [npm registry](https://registry.npmjs.org) |
| Vulnerabilities | [GitHub Advisory Database](https://github.com/advisories) |
| Closed pull requests | GitHub REST API, only with `pull-request-branch` |

The npm registry is required. If the other sources are unavailable, the action prints a warning and continues without them.

## Requirements

A Linux runner with `bash`, `curl`, `jq`, `tar`, `gzip` and GNU coreutils. They are preinstalled on GitHub-hosted Linux runners. Other runners are not supported, and the action fails on them.

## License

[MIT](LICENSE)
