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

# A later run of the same inputs pushes its own image under the same tag;
# only the digest names what was pushed.
@test "build.yml scans and attests each image by its digest, never its tag" {
  run docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    '.jobs.attest.steps[] | select(.uses | test("^(anchore/sbom-action|actions/attest)@")) | .with.image // .with."subject-digest"' \
    /workdir/.github/workflows/build.yml
  [ "$status" -eq 0 ]
  # Provenance first, then the scan and its SBOM.
  [ "$output" = '${{ matrix.digest }}
registry:${{ matrix.name }}@${{ matrix.digest }}
${{ matrix.digest }}' ]
}
