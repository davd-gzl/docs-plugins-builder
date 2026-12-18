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
    '.jobs.attest.steps[] | select(.name | test("^(Attest|Generate) ")) | .with."subject-digest" // .env.IMAGE' \
    /workdir/.github/workflows/build.yml
  [ "$status" -eq 0 ]
  # Provenance first, then the scan and its SBOM.
  [ "$output" = '${{ matrix.digest }}
${{ matrix.name }}@${{ matrix.digest }}
${{ matrix.digest }}' ]
  run docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    '.jobs.attest.steps[] | select(.name == "Generate the SBOM") | .run' \
    /workdir/.github/workflows/build.yml
  [ "$status" -eq 0 ]
  [[ "$output" == *' scan "registry:$IMAGE" '* ]]
}

# Runs the attest job's check step with the given kind, name and digest,
# as the owner WorkspaceCommons.
check_image() {
  local run_cmd
  run_cmd=$(docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    '.jobs.attest.steps[] | select(.name == "Check the image to attest") | .run' \
    /workdir/.github/workflows/build.yml)
  [ -n "$run_cmd" ]
  run env GITHUB_REPOSITORY_OWNER=WorkspaceCommons IMAGE_KIND="$1" IMAGE_NAME="$2" IMAGE_DIGEST="$3" \
    bash -e -c "$run_cmd"
}

DIGEST="sha256:$(printf 'a%.0s' {1..64})"

@test "attest accepts this owner's backend and frontend images by digest" {
  check_image backend ghcr.io/workspacecommons/docs-lti-x-backend "$DIGEST"
  [ "$status" -eq 0 ]
  check_image frontend ghcr.io/workspacecommons/docs-lti-frontend "$DIGEST"
  [ "$status" -eq 0 ]
}

# builder.yaml documents [a-z0-9-] for name, and push publishes all of these.
@test "attest accepts a repeated, leading or trailing hyphen in the image set's name" {
  local name
  for name in a--b lti- -lti; do
    check_image backend "ghcr.io/workspacecommons/docs-$name-backend" "$DIGEST"
    [ "$status" -eq 0 ]
  done
}

@test "attest refuses an image of another registry or owner" {
  check_image backend evil.example/workspacecommons/docs-lti-backend "$DIGEST"
  [ "$status" -eq 1 ]
  [[ "$output" == *'is not a backend image of this owner'* ]]
  check_image backend ghcr.io/someoneelse/docs-lti-backend "$DIGEST"
  [ "$status" -eq 1 ]
  [[ "$output" == *'is not a backend image of this owner'* ]]
}

@test "attest refuses a name whose suffix is not its kind, and an unknown kind" {
  check_image backend ghcr.io/workspacecommons/docs-lti-frontend "$DIGEST"
  [ "$status" -eq 1 ]
  [[ "$output" == *'is not a backend image of this owner'* ]]
  check_image other ghcr.io/workspacecommons/docs-lti-other "$DIGEST"
  [ "$status" -eq 1 ]
  [[ "$output" == *'unexpected image kind other'* ]]
}

@test "attest refuses a digest that is not a full sha256" {
  check_image backend ghcr.io/workspacecommons/docs-lti-backend "${DIGEST%a}"
  [ "$status" -eq 1 ]
  [[ "$output" == *'is not an image digest'* ]]
}

@test "attest logs in to ghcr.io whatever the image name says" {
  run docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    '.jobs.attest.steps[] | select(.name == "Log in to the registry") | .run' \
    /workdir/.github/workflows/build.yml
  [ "$status" -eq 0 ]
  [[ "$output" == *'docker login ghcr.io '* ]]
}

# Runs the build job's push step against a stub ./builder that writes
# the manifest only when $1 is "writes".
push_step() {
  local dir="$BATS_TEST_TMPDIR/push"
  mkdir -p "$dir"
  docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    '.jobs.build.steps[] | select(.name == "Push the images") | .run' \
    /workdir/.github/workflows/build.yml >"$dir/step.sh"
  [ -s "$dir/step.sh" ]
  if [[ $1 == writes ]]; then
    printf '#!/bin/sh\n[ -z "$PUSH_MANIFEST" ] || echo "[]" >"$PUSH_MANIFEST"\n' >"$dir/builder"
  else
    printf '#!/bin/sh\n:\n' >"$dir/builder"
  fi
  chmod +x "$dir/builder"
  export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github_output"
  : >"$GITHUB_OUTPUT"
  run env -C "$dir" PUSH_MANIFEST="$2" bash -e step.sh
}

@test "the push step hands the manifest to the attest job" {
  push_step writes "$BATS_TEST_TMPDIR/pushed.json"
  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = 'images=[]' ]
  # actionlint does not know which outputs a run step sets.
  run docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    '.jobs.build.outputs.images, .jobs.attest.strategy.matrix.include' \
    /workdir/.github/workflows/build.yml
  [ "$status" -eq 0 ]
  [ "$output" = '${{ steps.push.outputs.images }}
${{ fromJSON(needs.build.outputs.images) }}' ]
}

@test "the push step fails when builder wrote no manifest" {
  push_step silent "$BATS_TEST_TMPDIR/pushed.json"
  [ "$status" -ne 0 ]
  [[ "$output" == *'No such file or directory'* ]]
  [ ! -s "$GITHUB_OUTPUT" ]
}

@test "the push step reads no manifest on a private repository" {
  push_step silent ''
  [ "$status" -eq 0 ]
  [ ! -s "$GITHUB_OUTPUT" ]
}

@test "build.yml asks for the manifest and attests on a public repository alone" {
  run docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    '.jobs.build.steps[] | select(.name == "Push the images") | .env.PUSH_MANIFEST' \
    /workdir/.github/workflows/build.yml
  [ "$status" -eq 0 ]
  [[ "$output" == *"github.repository_visibility == 'public' && "* ]]
  run docker run --rm -v "$PWD:/workdir" "$YQ_IMAGE" eval \
    '.jobs.attest.if' /workdir/.github/workflows/build.yml
  [ "$status" -eq 0 ]
  [ "$output" = "\${{ github.repository_visibility == 'public' }}" ]
}
