#! /bin/bash
# Bind an unbound BATS variables that fail all tests when combined with 'set -o nounset'
export BATS_TEST_START_TIME="0"
export BATSLIB_FILE_PATH_REM=""
export BATSLIB_FILE_PATH_ADD=""

load '/workspace/target/bats_libs/bats-support/load.bash'
load '/workspace/target/bats_libs/bats-assert/load.bash'
load '/workspace/target/bats_libs/bats-file/load.bash'

setup() {
  export WORKDIR=/workspace
  export MAKE_DIR="${WORKDIR}"/build/make
  export CURL_CALLS="${BATS_TEST_TMPDIR}/curl_calls"

  export SERVED="${BATS_TEST_TMPDIR}/served"
  mkdir "${SERVED}"

  # The curl stub writes the URL as file content, so the expected checksum is sha256(url).
  # serve() sets other content for a URL. URLs containing "broken" fail like curl --fail does on HTTP 404.
  mkdir "${BATS_TEST_TMPDIR}/bin"
  cat > "${BATS_TEST_TMPDIR}/bin/curl" << 'EOF'
#!/usr/bin/env bash
output=""
url=""
while test "$#" -gt 0; do
  case "$1" in
    --output | --retry | --proto | --proto-redir) test "$1" != "--output" || output="$2"; shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
echo "${url}" >> "${CURL_CALLS}"
case "${url}" in
  *broken*) echo "curl: (22) The requested URL returned error: 404" >&2; exit 22 ;;
esac
served="${SERVED}/$(printf '%s' "${url}" | sha256sum | cut -d' ' -f1)"
if test -f "${served}"; then
  cp "${served}" "${output}"
else
  printf '%s' "${url}" > "${output}"
fi
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/curl"
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"

  export REPO="${BATS_TEST_TMPDIR}/repo"
  mkdir "${REPO}"
  cd "${REPO}"
  git init --quiet
}

commit_all() {
  git add --all
  git -c user.name=test -c user.email=test@example.com commit --quiet --message "test"
}

sha() {
  printf '%s' "$1" | sha256sum | cut -d' ' -f1
}

# serve <url> <content>: the curl stub returns <content> for <url>.
serve() {
  printf '%s' "$2" > "${SERVED}/$(sha "$1")"
}

@test "recomputes the checksum when the version changed and leaves other lines untouched" {
  cat > Dockerfile << 'EOF'
FROM alpine AS downloader
# renovate: datasource=github-tags depName=swagger-api/swagger-ui
ENV SWAGGERUI_VERSION=5.35.0
ENV SWAGGERUI_URL=https://example.com/swagger-ui/v${SWAGGERUI_VERSION}.zip
ENV SWAGGERUI_CHECKSUM=old
RUN curl "${SWAGGERUI_URL}"
EOF
  commit_all
  sed -i 's/5.35.0/5.36.0/' Dockerfile

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_equal "$(cat Dockerfile)" "FROM alpine AS downloader
# renovate: datasource=github-tags depName=swagger-api/swagger-ui
ENV SWAGGERUI_VERSION=5.36.0
ENV SWAGGERUI_URL=https://example.com/swagger-ui/v\${SWAGGERUI_VERSION}.zip
ENV SWAGGERUI_CHECKSUM=$(sha https://example.com/swagger-ui/v5.36.0.zip)
RUN curl \"\${SWAGGERUI_URL}\""
}

@test "does not download when no URL changed" {
  cat > Dockerfile << 'EOF'
ENV APP_VERSION=1.0.0
ENV APP_URL=https://example.com/app-${APP_VERSION}.tar.gz
ENV APP_CHECKSUM=unchanged
EOF
  commit_all

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_file_not_exists "${CURL_CALLS}"
  assert_file_contains Dockerfile '^ENV APP_CHECKSUM=unchanged$'
}

@test "computes the checksum of a pair that does not exist in HEAD" {
  echo "FROM alpine" > Dockerfile
  commit_all
  cat >> Dockerfile << 'EOF'
ENV APP_VERSION=1.0.0
ENV APP_URL=https://example.com/app-${APP_VERSION}.tar.gz
ENV APP_CHECKSUM=
EOF

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_file_contains Dockerfile "^ENV APP_CHECKSUM=$(sha https://example.com/app-1.0.0.tar.gz)\$"
}

@test "only recomputes the pair whose URL changed" {
  cat > Dockerfile << 'EOF'
ENV ONE_VERSION=1.0.0
ENV ONE_URL=https://example.com/one-${ONE_VERSION}.zip
ENV ONE_CHECKSUM=one
ENV TWO_VERSION=2.0.0
ENV TWO_URL=https://example.com/two-${TWO_VERSION}.zip
ENV TWO_CHECKSUM=two
EOF
  commit_all
  sed -i 's/2.0.0/2.1.0/' Dockerfile

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_equal "$(cat "${CURL_CALLS}")" "https://example.com/two-2.1.0.zip"
  assert_file_contains Dockerfile '^ENV ONE_CHECKSUM=one$'
  assert_file_contains Dockerfile "^ENV TWO_CHECKSUM=$(sha https://example.com/two-2.1.0.zip)\$"
}

@test "resolves several variables in the URL and supports ARG" {
  cat > Dockerfile << 'EOF'
ARG MIRROR=https://mirror.example.com
ARG APP_VERSION=1.0.0
ARG APP_URL=${MIRROR}/app/${APP_VERSION}/app.zip
ARG APP_CHECKSUM=old
EOF
  commit_all
  sed -i 's/1.0.0/1.1.0/' Dockerfile

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_file_contains Dockerfile "^ARG APP_CHECKSUM=$(sha https://mirror.example.com/app/1.1.0/app.zip)\$"
}

@test "fails when a checksum has no URL" {
  cat > Dockerfile << 'EOF'
ENV APP_VERSION=1.0.0
ENV APP_CHECKSUM=old
EOF
  commit_all

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_failure
  assert_output --partial "APP_URL"
}

@test "fails when a variable in the URL cannot be resolved" {
  cat > Dockerfile << 'EOF'
ENV APP_URL=https://example.com/app-${UNKNOWN_VERSION}.zip
ENV APP_CHECKSUM=old
EOF
  commit_all

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_failure
  assert_output --partial "UNKNOWN_VERSION"
}

@test "fails and leaves the file unchanged when a download fails" {
  cat > Dockerfile << 'EOF'
ENV ONE_VERSION=1.0.0
ENV ONE_URL=https://example.com/one-${ONE_VERSION}.zip
ENV ONE_CHECKSUM=one
ENV TWO_VERSION=2.0.0
ENV TWO_URL=https://example.com/two-${TWO_VERSION}.zip
ENV TWO_CHECKSUM=two
EOF
  commit_all
  sed -i -e 's/1.0.0/1.1.0/' -e 's/2.0.0/broken/' Dockerfile
  local before
  before="$(cat Dockerfile)"

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_failure
  assert_output --partial "404"
  assert_equal "$(cat Dockerfile)" "${before}"
}

@test "fails outside of a git repository" {
  rm -rf .git
  cat > Dockerfile << 'EOF'
ENV APP_URL=https://example.com/app.zip
ENV APP_CHECKSUM=old
EOF

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_failure
  assert_output --partial "not inside a git repository"
}

@test "reads and updates a multi-line ENV instruction with quoted values" {
  cat > Dockerfile << 'EOF2'
ENV ONE_VERSION=1.0.0 \
    TWO_VERSION=2.0.0
ENV ONE_URL="https://example.com/one-${ONE_VERSION}.zip" \
    # a comment inside the instruction
    ONE_CHECKSUM="one" \
    TWO_URL=https://example.com/two-${TWO_VERSION}.zip \
    TWO_CHECKSUM=two
RUN true
EOF2
  commit_all
  sed -i -e 's/1.0.0/1.1.0/' -e 's/2.0.0/2.1.0/' Dockerfile

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_equal "$(cat Dockerfile)" "ENV ONE_VERSION=1.1.0 \\
    TWO_VERSION=2.1.0
ENV ONE_URL=\"https://example.com/one-\${ONE_VERSION}.zip\" \\
    # a comment inside the instruction
    ONE_CHECKSUM=\"$(sha https://example.com/one-1.1.0.zip)\" \\
    TWO_URL=https://example.com/two-\${TWO_VERSION}.zip \\
    TWO_CHECKSUM=$(sha https://example.com/two-2.1.0.zip)
RUN true"
}

@test "reads and updates several variables on one line" {
  cat > Dockerfile << 'EOF2'
ARG APP_VERSION=1.0.0 OTHER=x
ENV APP_URL=https://example.com/app-${APP_VERSION}.zip APP_CHECKSUM='old' LABEL="a b"
EOF2
  commit_all
  sed -i 's/1.0.0/1.1.0/' Dockerfile

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_equal "$(sed -n 2p Dockerfile)" "ENV APP_URL=https://example.com/app-\${APP_VERSION}.zip APP_CHECKSUM='$(sha https://example.com/app-1.1.0.zip)' LABEL=\"a b\""
}

@test "does not touch variables outside of ENV and ARG instructions" {
  cat > Dockerfile << 'EOF2'
ENV APP_VERSION=1.0.0
ENV APP_URL=https://example.com/app-${APP_VERSION}.zip
ENV APP_CHECKSUM=old
RUN echo \
    env APP_CHECKSUM=keep \
 && true
# ENV APP_CHECKSUM=keep \
LABEL APP_CHECKSUM=keep
EOF2
  commit_all
  sed -i 's/1.0.0/1.1.0/' Dockerfile

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_file_contains Dockerfile "^ENV APP_CHECKSUM=$(sha https://example.com/app-1.1.0.zip)\$"
  assert_equal "$(grep -c 'APP_CHECKSUM=keep' Dockerfile)" "3"
}

@test "fails when the URL uses a variable from the same instruction, like Docker does not resolve it" {
  cat > Dockerfile << 'EOF2'
ENV APP_VERSION=1.0.0 APP_URL=https://example.com/app-${APP_VERSION}.zip APP_CHECKSUM=old
EOF2
  commit_all

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_failure
  assert_output --partial "APP_VERSION"
}

@test "resolves variables per stage" {
  cat > Dockerfile << 'EOF2'
FROM alpine AS one
ENV APP_VERSION=1.0.0
ENV APP_URL=https://example.com/app-${APP_VERSION}.zip
ENV APP_CHECKSUM=old
FROM alpine AS two
ENV OTHER_URL=https://example.com/other-${APP_VERSION}.zip
ENV OTHER_CHECKSUM=old
EOF2
  commit_all

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_failure
  assert_output --partial "OTHER_URL has unresolved variables"
}

@test "takes the checksum from a checksum URL with a bare hash after verifying the download" {
  cat > Dockerfile << 'EOF2'
ARG APP_VERSION=1.0.0
ARG APP_URL=https://example.com/app-${APP_VERSION}.zip
ARG APP_CHECKSUM_URL=https://example.com/app-${APP_VERSION}.zip.sha256
ARG APP_CHECKSUM=old
EOF2
  commit_all
  sed -i 's/1.0.0/1.1.0/' Dockerfile
  serve https://example.com/app-1.1.0.zip.sha256 "$(sha https://example.com/app-1.1.0.zip)
"

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_equal "$(cat "${CURL_CALLS}")" "https://example.com/app-1.1.0.zip
https://example.com/app-1.1.0.zip.sha256"
  assert_file_contains Dockerfile "^ARG APP_CHECKSUM=$(sha https://example.com/app-1.1.0.zip)\$"
}

@test "picks the entry of the downloaded file from a sha256sum list" {
  cat > Dockerfile << 'EOF2'
ARG APP_VERSION=1.0.0
ARG APP_URL=https://example.com/download/${APP_VERSION}/app-linux.zip
ARG APP_CHECKSUM_URL=https://example.com/download/${APP_VERSION}/SHA256SUMS
ARG APP_CHECKSUM=old
EOF2
  commit_all
  sed -i 's/1.0.0/1.1.0/' Dockerfile
  local upper
  upper="$(sha https://example.com/download/1.1.0/app-linux.zip | tr 'a-f' 'A-F')"
  serve https://example.com/download/1.1.0/SHA256SUMS "$(sha other)  app-darwin.zip
${upper} *app-linux.zip
$(sha another)  app-windows.zip
"

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_file_contains "${CURL_CALLS}" '^https://example.com/download/1.1.0/SHA256SUMS$'
  assert_file_contains Dockerfile "^ARG APP_CHECKSUM=$(sha https://example.com/download/1.1.0/app-linux.zip)\$"
}

@test "fails when the checksum list has no entry for the downloaded file" {
  cat > Dockerfile << 'EOF2'
ARG APP_VERSION=1.0.0
ARG APP_URL=https://example.com/download/${APP_VERSION}/app-linux.zip
ARG APP_CHECKSUM_URL=https://example.com/download/${APP_VERSION}/SHA256SUMS
ARG APP_CHECKSUM=old
EOF2
  commit_all
  sed -i 's/1.0.0/1.1.0/' Dockerfile
  serve https://example.com/download/1.1.0/SHA256SUMS "$(sha other)  app-darwin.zip
$(sha another)  app-windows.zip
"
  local before
  before="$(cat Dockerfile)"

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_failure
  assert_output --partial "app-linux.zip"
  assert_equal "$(cat Dockerfile)" "${before}"
}

@test "fails and leaves the file unchanged when the upstream checksum does not match the download" {
  cat > Dockerfile << 'EOF2'
ARG APP_VERSION=1.0.0
ARG APP_URL=https://example.com/app-${APP_VERSION}.zip
ARG APP_CHECKSUM_URL=https://example.com/app-${APP_VERSION}.zip.sha256
ARG APP_CHECKSUM=old
EOF2
  commit_all
  sed -i 's/1.0.0/1.1.0/' Dockerfile
  serve https://example.com/app-1.1.0.zip.sha256 "$(sha tampered)  app-1.1.0.zip"
  local before
  before="$(cat Dockerfile)"

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_failure
  assert_output --partial "$(sha tampered)"
  assert_output --partial "$(sha https://example.com/app-1.1.0.zip)"
  assert_equal "$(cat Dockerfile)" "${before}"
}

@test "fails and leaves the file unchanged when the checksum URL cannot be downloaded" {
  cat > Dockerfile << 'EOF2'
ARG APP_VERSION=1.0.0
ARG APP_URL=https://example.com/app-${APP_VERSION}.zip
ARG APP_CHECKSUM_URL=https://example.com/broken/app-${APP_VERSION}.zip.sha256
ARG APP_CHECKSUM=old
EOF2
  commit_all
  sed -i 's/1.0.0/1.1.0/' Dockerfile
  local before
  before="$(cat Dockerfile)"

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_failure
  assert_output --partial "404"
  assert_equal "$(cat Dockerfile)" "${before}"
}

@test "fails when a variable in the checksum URL cannot be resolved" {
  cat > Dockerfile << 'EOF2'
ARG APP_URL=https://example.com/app.zip
ARG APP_CHECKSUM_URL=https://example.com/app-${UNKNOWN_VERSION}.zip.sha256
ARG APP_CHECKSUM=old
EOF2
  commit_all

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_failure
  assert_output --partial "APP_CHECKSUM_URL has unresolved variables"
}

@test "recomputes the checksum when only the checksum URL changed" {
  cat > Dockerfile << 'EOF2'
ARG APP_URL=https://example.com/app.zip
ARG APP_CHECKSUM_URL=https://example.com/app.zip.sha256
ARG APP_CHECKSUM=old
EOF2
  commit_all
  sed -i 's/app.zip.sha256/SHA256SUMS/' Dockerfile
  serve https://example.com/SHA256SUMS "$(sha https://example.com/app.zip)  app.zip"

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_file_contains Dockerfile "^ARG APP_CHECKSUM=$(sha https://example.com/app.zip)\$"
}

@test "verifies the pinned checksum when a checksum URL is added" {
  cat > Dockerfile << 'EOF2'
ARG APP_URL=https://example.com/app.zip
ARG APP_CHECKSUM=old
EOF2
  commit_all
  sed -i 's#^ARG APP_CHECKSUM=old$#ARG APP_CHECKSUM_URL=https://example.com/app.zip.sha256\n&#' Dockerfile
  serve https://example.com/app.zip.sha256 "$(sha https://example.com/app.zip)"

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_file_contains Dockerfile "^ARG APP_CHECKSUM=$(sha https://example.com/app.zip)\$"
}

@test "picks the entry of the downloaded file from a BSD-style checksum list" {
  cat > Dockerfile << 'EOF2'
ARG APP_VERSION=1.0.0
ARG APP_URL=https://example.com/download/${APP_VERSION}/app-linux.zip
ARG APP_CHECKSUM_URL=https://example.com/download/${APP_VERSION}/CHECKSUM.SHA256
ARG APP_CHECKSUM=old
EOF2
  commit_all
  sed -i 's/1.0.0/1.1.0/' Dockerfile
  serve https://example.com/download/1.1.0/CHECKSUM.SHA256 "SHA256 (app-darwin.zip) = $(sha other)
SHA256 (app-linux.zip) = $(sha https://example.com/download/1.1.0/app-linux.zip)
SHA256 (app-windows.zip) = $(sha another)
"

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_file_contains "${CURL_CALLS}" '^https://example.com/download/1.1.0/CHECKSUM.SHA256$'
  assert_file_contains Dockerfile "^ARG APP_CHECKSUM=$(sha https://example.com/download/1.1.0/app-linux.zip)\$"
}

@test "takes the SHA256 line from a BSD-style file with several algorithms" {
  cat > Dockerfile << 'EOF2'
ARG APP_VERSION=1.0.0
ARG APP_URL=https://example.com/app-${APP_VERSION}.zip
ARG APP_CHECKSUM_URL=https://example.com/app-${APP_VERSION}.zip.CHECKSUM
ARG APP_CHECKSUM=old
EOF2
  commit_all
  sed -i 's/1.0.0/1.1.0/' Dockerfile
  serve https://example.com/app-1.1.0.zip.CHECKSUM "SHA512 (app-1.1.0.zip) = $(sha a)$(sha b)
SHA256 (app-1.1.0.zip) = $(sha https://example.com/app-1.1.0.zip)
"

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_success
  assert_file_contains Dockerfile "^ARG APP_CHECKSUM=$(sha https://example.com/app-1.1.0.zip)\$"
}

@test "fails when the BSD-style checksum list has no entry for the downloaded file" {
  cat > Dockerfile << 'EOF2'
ARG APP_VERSION=1.0.0
ARG APP_URL=https://example.com/download/${APP_VERSION}/app-linux.zip
ARG APP_CHECKSUM_URL=https://example.com/download/${APP_VERSION}/CHECKSUM.SHA256
ARG APP_CHECKSUM=old
EOF2
  commit_all
  sed -i 's/1.0.0/1.1.0/' Dockerfile
  serve https://example.com/download/1.1.0/CHECKSUM.SHA256 "SHA256 (app-darwin.zip) = $(sha other)
SHA256 (app-windows.zip) = $(sha another)
"
  local before
  before="$(cat Dockerfile)"

  run "${MAKE_DIR}/renovate.sh" update-dockerfile-checksums Dockerfile

  assert_failure
  assert_output --partial "app-linux.zip"
  assert_equal "$(cat Dockerfile)" "${before}"
}
