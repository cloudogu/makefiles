# Updating Dockerfile download checksums with Renovate

Renovate bumps `<PREFIX>_VERSION` in a Dockerfile but cannot update the checksum of the file that version points to.
`make update-dockerfile-checksums` (from `build/make/renovate.mk`) does that. Renovate runs it as a `postUpgradeTask`, so the new checksum lands in the same commit as the version bump and the PR stays auto-mergeable.

## Dockerfile convention

Every download gets three variables with the same prefix (four with the optional `<PREFIX>_CHECKSUM_URL`).
Put each variable in its own `ARG` line, all in the download stage, in the order
`<PREFIX>_VERSION`, `<PREFIX>_URL`, `<PREFIX>_CHECKSUM_URL`, `<PREFIX>_CHECKSUM`:

```dockerfile
FROM registry.cloudogu.com/official/base:3.24.4-1 AS downloader

# renovate: datasource=github-releases depName=nodejs/node extractVersion=^v(?<version>.*)$
ARG NODE_VERSION=22.11.0
ARG NODE_URL=https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz
ARG NODE_CHECKSUM_URL=https://nodejs.org/dist/v${NODE_VERSION}/SHASUMS256.txt
ARG NODE_CHECKSUM=83bf07dd343002a26211cf1fcd46a9d9534219aad42ee02847816940bf610a72

RUN curl --fail --silent --show-error --location --retry 3 "${NODE_URL}" -o /tmp/node.tar.xz \
 && echo "${NODE_CHECKSUM}  /tmp/node.tar.xz" | sha256sum -c -
```

- `<PREFIX>_VERSION` is maintained by Renovate. The `# renovate:` comment has to sit directly above it, without an empty line in between,
  or Renovate does not find the version.
- `<PREFIX>_URL` builds the download URL from `${...}` references to variables defined earlier in the download stage. Renovate never touches it.
- `<PREFIX>_CHECKSUM_URL` is optional, see [Upstream checksum file](#upstream-checksum-file).
- `<PREFIX>_CHECKSUM` is the sha256 of the download, maintained by `make update-dockerfile-checksums`.
- The download stage keeps curl and the downloaded files out of the final image. `COPY --from=` only the result into the stage that needs it.

### Other supported forms

The target also reads the forms below, and `ENV` instead of `ARG`. They work as long as all variables stay in the download stage
and each URL comes in a later instruction than the variables it uses. Otherwise the target fails with "unresolved variables".

One instruction continued with `\`:

```dockerfile
ARG APP_VERSION=1.0.0 \
    OTHER_VERSION=2.0.0
ARG APP_URL=https://example.com/app-${APP_VERSION}.zip \
    APP_CHECKSUM=3d45cd8edc920a4a37f6c0d6d8b222c104c393ece1bc3ea5ff2bf37597044b50
```

Several variables on one line:

```dockerfile
ARG APP_VERSION=1.0.0 OTHER_VERSION=2.0.0
ARG APP_URL=https://example.com/app-${APP_VERSION}.zip APP_CHECKSUM=3d45cd8edc920a4a37f6c0d6d8b222c104c393ece1bc3ea5ff2bf37597044b50
```

Values can be quoted (`APP_CHECKSUM="3d45..."`). The quotes are kept when the checksum is updated.
The legacy form `ENV NAME value` (without `=`) is ignored.

### Upstream checksum file

If upstream publishes a sha256 file for the download, add its URL as `<PREFIX>_CHECKSUM_URL`:

```dockerfile
ARG TINI_VERSION=0.19.0
ARG TINI_URL=https://github.com/krallin/tini/releases/download/v${TINI_VERSION}/tini-static-amd64
ARG TINI_CHECKSUM_URL=https://github.com/krallin/tini/releases/download/v${TINI_VERSION}/tini-static-amd64.sha256sum
ARG TINI_CHECKSUM=c5b0666b4cb676901f90dfcb37106783c5fe2077b04590973b885950611b30ee
```

The target then downloads both files and compares the sha256 of the download with upstream's value.
If they differ, the target fails and leaves the Dockerfile unchanged.
This catches broken downloads and mirrors that serve a different file.
It does not catch a compromised release when the checksum file lives next to the artifact, because an attacker can replace both.

The Docker build only uses the pinned `<PREFIX>_CHECKSUM`. `<PREFIX>_CHECKSUM_URL` is only read by the target, so the build never trusts a remote checksum file.

Supported formats:

- a bare hash: `3d45...`
- `sha256sum` output with one or more entries (e.g. `checksums.txt`): `3d45...  app-1.0.0.zip` or `3d45... *app-1.0.0.zip`
- BSD format (`sha256sum --tag`, `shasum -a 256 --tag`) with one or more entries: `SHA256 (app-1.0.0.zip) = 3d45...`

The target takes the entry whose file name equals the last path segment of `<PREFIX>_URL`, without query string or fragment
(`.../app.zip?raw=1` matches `app.zip`). Paths in entries are reduced to the file name (`./dist/app.zip` matches `app.zip`).
If no entry matches and the file has exactly one sha256, it takes that hash. Otherwise the target fails.
Other formats (`openssl dgst` output, sha512 only, JSON, signatures) are not supported.

## How `make update-dockerfile-checksums` works

For each file in `CHECKSUM_FILES` (default: `Dockerfile`):

1. Read all `ARG`/`ENV` variables from the working copy and from `HEAD` and expand `${...}` references in file order.
2. For every `<PREFIX>_CHECKSUM`, resolve `<PREFIX>_URL` and, if set, `<PREFIX>_CHECKSUM_URL`. A missing `<PREFIX>_URL` or an unresolved variable is an error.
3. Skip the download if both resolved URLs are the same as in `HEAD` and `<PREFIX>_CHECKSUM` already exists in `HEAD`.
4. Otherwise download the URL and compute the sha256.
   With `<PREFIX>_CHECKSUM_URL`, also download the checksum file and fail if its hash differs.
   Both downloads only work over HTTPS, redirects included, and use `curl --fail`, so HTTP errors fail the target.
5. Write the checksums only after all downloads succeeded. On any error, no file is changed.

Adding `<PREFIX>_CHECKSUM_URL` to an existing download counts as a change, so the next run checks the pinned checksum against upstream.

Comparing against `HEAD` works on every branch (`develop`, `11.2/develop`, feature branches) and needs no Renovate templating.
Locally: bump the version, run `make update-dockerfile-checksums`, commit.

To add a new download, write all its lines with an empty checksum (`ARG <PREFIX>_CHECKSUM=`),
run `make update-dockerfile-checksums` and commit.

If a version bump is committed without running the target, `HEAD` already has the new URL and the stale checksum stays.
The Docker build then fails at `sha256sum -c`. Fix the checksum by hand.

## Dogu setup

`Makefile`:

```makefile
# Optional, defaults to Dockerfile. Space-separated paths relative to the repository root.
CHECKSUM_FILES=Dockerfile integrationTests/Dockerfile

include build/make/renovate.mk
```

`CHECKSUM_FILES` only takes Dockerfiles; `**/[Dd]ockerfile*` in the Renovate rule below already covers them.

`renovate.json` package rule:

```json
{
  "description": "Update download checksums in Dockerfile",
  "matchManagers": ["custom.regex"],
  "matchFileNames": ["**/[Dd]ockerfile*"],
  "postUpgradeTasks": {
    "commands": ["make update-dockerfile-checksums"],
    "fileFilters": ["**/[Dd]ockerfile*"],
    "executionMode": "branch"
  }
}
```

The self-hosted Renovate needs `make update-dockerfile-checksums` in its `allowedCommands`.
