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

# Prints the run script of build.yml's build-job step named $1.
build_step_run() {
  docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    ".jobs.build.steps[] | select(.name == \"$1\") | .run" /workdir/.github/workflows/build.yml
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
  run_cmd=$(build_step_run 'Derive the registry from the repository owner')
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

# Runs the digests step on the list `./builder push` writes, with REGISTRY as
# the derive step sets it; what it hands the attest job lands in
# $BATS_TEST_TMPDIR/out.
run_digests_step() {
  local run_cmd
  run_cmd=$(build_step_run 'Read the pushed image digests')
  [ -n "$run_cmd" ]
  printf '%s\n' "$1" >"$BATS_TEST_TMPDIR/pushed.json"
  : >"$BATS_TEST_TMPDIR/out"
  run env REGISTRY=ghcr.io/workspacecommons PUSH_MANIFEST="$BATS_TEST_TMPDIR/pushed.json" \
    GITHUB_OUTPUT="$BATS_TEST_TMPDIR/out" bash -e -c "$run_cmd"
}

D64=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef

@test "build.yml digests step hands the attest job the list ./builder push wrote" {
  local list="[{\"kind\":\"backend\",\"name\":\"ghcr.io/workspacecommons/docs-lti-backend\",\"digest\":\"sha256:$D64\"},{\"kind\":\"frontend\",\"name\":\"ghcr.io/workspacecommons/docs-lti-frontend\",\"digest\":\"sha256:$D64\"}]"
  run_digests_step "$list"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/out")" = "images=$list" ]
}

@test "build.yml digests step refuses a list the signing job should not trust" {
  local backend="{\"kind\":\"backend\",\"name\":\"ghcr.io/workspacecommons/docs-lti-backend\",\"digest\":\"sha256:$D64\"}"
  local bad
  for bad in \
    "[$backend]" \
    "[$backend,$backend]" \
    "[$backend,{\"kind\":\"frontend\",\"name\":\"ghcr.io/someone-else/docs-lti-frontend\",\"digest\":\"sha256:$D64\"}]" \
    "[$backend,{\"kind\":\"frontend\",\"name\":\"ghcr.io/workspacecommons/docs-lti-backend\",\"digest\":\"sha256:$D64\"}]" \
    "[$backend,{\"kind\":\"frontend\",\"name\":\"ghcr.io/workspacecommons/docs-lti-frontend\",\"digest\":\"sha256:short\"}]"; do
    run_digests_step "$bad"
    [ "$status" -eq 1 ]
    [[ "$output" == *'unexpected pushed-image list'* ]]
    [ ! -s "$BATS_TEST_TMPDIR/out" ]
  done
}
