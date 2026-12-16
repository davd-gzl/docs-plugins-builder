#!/usr/bin/env bats

# Like renovate.bats, these tests need a Docker daemon with network access
# (to pull the linting images), so they live outside the non-recursive
# `docker run --rm -v "$PWD:/code" bats/bats:1.11.1 tests` invocation. Run
# directly on a host with Docker, e.g. `bats tests/manual/ci-workflow.bats`.

ACTIONLINT_IMAGE="rhysd/actionlint:1.7.7"
SHELLCHECK_IMAGE="koalaman/shellcheck:v0.11.0"
YQ_IMAGE="mikefarah/yq:4.44.3"

setup() {
  cd "$(dirname "$(dirname "$BATS_TEST_DIRNAME")")" || exit
}

@test "ci.yml is a schema-valid, semantically correct GitHub Actions workflow" {
  run docker run --rm -v "$PWD:/repo" -w /repo "$ACTIONLINT_IMAGE" .github/workflows/ci.yml
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "the shellcheck step's command actually passes against the current builder script" {
  run docker run --rm -v "$PWD:/mnt" "$SHELLCHECK_IMAGE" -x builder
  [ "$status" -eq 0 ]
}

@test "ci.yml contains no secrets context reference or hardcoded credential-like value" {
  run grep -inE 'secret|password|token|api[_-]?key' .github/workflows/ci.yml
  [ "$status" -eq 1 ]
}

@test "build.yml is a schema-valid, semantically correct GitHub Actions workflow" {
  run docker run --rm -v "$PWD:/repo" -w /repo "$ACTIONLINT_IMAGE" .github/workflows/build.yml
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "build.yml only ever references the GITHUB_TOKEN secret, never prints it" {
  run grep -inE 'secret|password|api[_-]?key' .github/workflows/build.yml
  [ "$status" -eq 0 ]
  [[ "$output" == *'secrets.GITHUB_TOKEN'* ]]
  [[ "$output" != *'echo'*'REGISTRY_PASSWORD'* ]]
}

@test "build.yml derives a lowercase ghcr.io registry from a mixed-case repository owner" {
  local run_cmd
  run_cmd=$(docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    '.jobs.build.steps[] | select(.name == "Derive the registry from the repository owner") | .run' \
    /workdir/.github/workflows/build.yml)
  [ -n "$run_cmd" ]

  export GITHUB_ENV="$BATS_TEST_TMPDIR/github_env"
  : > "$GITHUB_ENV"
  GITHUB_REPOSITORY_OWNER="WorkspaceCommons" bash -c "$run_cmd"

  run cat "$GITHUB_ENV"
  [ "$status" -eq 0 ]
  [ "$output" = "REGISTRY=ghcr.io/workspacecommons" ]
}

@test "build.yml chains test, build, smoke and push in order after checkout" {
  run docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    '.jobs.build.steps[] | .run // ("uses:" + .uses)' /workdir/.github/workflows/build.yml
  [ "$status" -eq 0 ]
  local steps="$output"
  [[ "$steps" == *'uses:actions/checkout'*'./builder test'*'./builder build'*'./builder smoke'*'./builder push'* ]]
}

@test "build.yml declares packages:write at the job level" {
  run docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    '.jobs.build.permissions.packages' /workdir/.github/workflows/build.yml
  [ "$status" -eq 0 ]
  [ "$output" = "write" ]
}

# The digests step runs here against a stub docker, not a live publish: one
# image sits on a registry with a port, the other lists a mirror's digest first.
@test "build.yml digests step names each pushed image with its digest, matching RepoDigests by name" {
  local run_cmd
  run_cmd=$(docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    '.jobs.build.steps[] | select(.name == "Read the pushed image digests") | .run' \
    /workdir/.github/workflows/build.yml)
  [ -n "$run_cmd" ]

  local stub_bin="$BATS_TEST_TMPDIR/bin" runner="$BATS_TEST_TMPDIR/runner" out="$BATS_TEST_TMPDIR/out"
  mkdir -p "$stub_bin" "$runner"
  printf '%s\n' \
    'pushing ghcr.io/workspacecommons/docs-lti-backend:4.2.0-lti-929ca8e5' \
    'pushing registry.local:5000/workspacecommons/docs-lti-frontend:4.2.0-lti-929ca8e5' \
    >"$runner/push.log"
  cat >"$stub_bin/docker" <<'STUB'
#!/usr/bin/env bash
# stub: `docker image inspect` prints RepoDigests, a foreign one first.
set -euo pipefail
[[ "${1:-} ${2:-}" = 'image inspect' ]] || { printf 'unexpected docker call: %s\n' "$*" >&2; exit 1; }
image=$5
name=${image%:*}
case "$name" in
  *-backend)
    printf 'mirror.example/%s@sha256:foreign\n' "$name"
    printf '%s@sha256:backend-image-digest\n' "$name"
    ;;
  *-frontend)
    printf '%s@sha256:frontend-image-digest\n' "$name"
    ;;
  *) printf 'no stub digest for %s\n' "$image" >&2; exit 1 ;;
esac
STUB
  chmod +x "$stub_bin/docker"
  : >"$out"

  run env RUNNER_TEMP="$runner" GITHUB_OUTPUT="$out" PATH="$stub_bin:$PATH" bash -c "$run_cmd"
  [ "$status" -eq 0 ]
  run sed 's/^images=//' "$out"
  [ "$output" = '[{"kind":"backend","name":"ghcr.io/workspacecommons/docs-lti-backend","digest":"sha256:backend-image-digest"},{"kind":"frontend","name":"registry.local:5000/workspacecommons/docs-lti-frontend","digest":"sha256:frontend-image-digest"}]' ]
}

@test "build.yml digests step refuses a push log without exactly two pushed images" {
  local run_cmd
  run_cmd=$(docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    '.jobs.build.steps[] | select(.name == "Read the pushed image digests") | .run' \
    /workdir/.github/workflows/build.yml)
  [ -n "$run_cmd" ]

  local runner="$BATS_TEST_TMPDIR/runner" out="$BATS_TEST_TMPDIR/out2"
  mkdir -p "$runner"
  printf '%s\n' \
    'pushing ghcr.io/workspacecommons/docs-lti-backend:4.2.0-lti-929ca8e5' \
    >"$runner/push.log"
  : >"$out"

  run env RUNNER_TEMP="$runner" GITHUB_OUTPUT="$out" bash -c "$run_cmd"
  [ "$status" -eq 1 ]
  [[ "$output" == *'expected 2 pushed images, found 1'* ]]
}
