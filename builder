#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"
CONFIG_FILE="${BUILDER_YAML:-builder.yaml}"
# yq runs from its pinned image so every fork parses the same way; Docker
# is already the hard dependency, so this adds no host install.
YQ_IMAGE="mikefarah/yq:4.44.3"
# Plugin sources are packed in throwaway containers built from the same
# base images Docs' own Dockerfiles pin, so neither npm nor pip is ever
# installed on the host.
NODE_IMAGE="node:24-alpine"
PYTHON_IMAGE="python:3.14.8-alpine"
# Where build drops the packed wheels and tarballs; wiped and recreated
# on every run, and gitignored.
PLUGINS_DIR="$PWD/.builder/plugins"

# The helpers live in lib/ so that no single file outgrows the 400-line budget.
# shellcheck source=lib/pure.sh
source lib/pure.sh
# shellcheck source=lib/sources.sh
source lib/sources.sh

usage() { printf 'Usage: ./builder {plan | build | test | smoke | push}\n' >&2; }

# Resolve the Docs commit, compute the tag and export every variable
# docker-bake.hcl consumes, once for plan and build so the two commands
# derive tags, image names and label values in exactly one place.
prepare_bake() {
  local kind
  load_env
  DOCS_SHA=$(resolve_docs_sha "$DOCS_REPOSITORY" "$DOCS_VERSION") || return 1
  TAG=$(compute_tag "$DOCS_VERSION" "$DOCS_SHA" "$NAME" "$BACKEND_PLUGINS" "$FRONTEND_PLUGINS")
  VERSION="$DOCS_VERSION"
  UNRELEASED=""
  kind=$(classify_docs_version "$DOCS_VERSION") || return 1
  [[ "$kind" == sha ]] && UNRELEASED="$DOCS_SHA"
  export DOCS_REPOSITORY DOCS_SHA BACKEND_PLUGINS FRONTEND_PLUGINS \
    REGISTRY TAG VERSION SOURCE_URL UNRELEASED NAME LOCAL_PLUGINS
}

# Preview of `build`'s inputs; run it before spending time on a docker build.
plan() {
  local backend_image frontend_image
  prepare_bake || return 1
  SOURCE_URL=$(resolve_source_url)
  export SOURCE_URL
  backend_image=$(image_ref backend "$TAG")
  frontend_image=$(image_ref frontend "$TAG")
  printf 'DOCS_SHA: %s\n' "$DOCS_SHA"
  printf 'backend image: %s\n' "$backend_image"
  printf 'frontend image: %s\n' "$frontend_image"
  printf 'DOCS_BACKEND_PLUGINS=%s\n' "$BACKEND_PLUGINS"
  printf 'DOCS_FRONTEND_PLUGINS=%s\n' "$FRONTEND_PLUGINS"
  if [[ "$(classify_docs_version "$DOCS_VERSION")" == sha ]]; then
    printf 'WARNING: DOCS_VERSION %s is an unreleased commit; images are tagged <short-sha>-<name>-<hash>\n' "$DOCS_VERSION"
  fi
  docker buildx bake --print -f docker-bake.hcl
}

# BuildKit fetches the git context of Docs itself, without the credentials git
# uses here, so a private Docs repository needs its own: an ssh URL
# (git@github.com:<org>/docs.git) forwards the agent of the caller, and
# GIT_AUTH_TOKEN, when exported, goes to BuildKit as a secret. Nothing is read
# from a file or written to an argument list.
bake_auth_args() {
  BAKE_AUTH=()
  if [[ "$DOCS_REPOSITORY" == git@* || "$DOCS_REPOSITORY" == ssh://* ]]; then
    BAKE_AUTH+=(--set '*.ssh=default')
  fi
  if [[ -n "${GIT_AUTH_TOKEN:-}" ]]; then
    BAKE_AUTH+=(--set '*.secrets=id=GIT_AUTH_TOKEN,env=GIT_AUTH_TOKEN')
  fi
}

# Never clone: BuildKit fetches the remote context itself. docker-bake.hcl
# declares the targets, labels and tags; the script supplies them as the
# exported variables above and runs the whole build in one bake call.
build() {
  local backend_image frontend_image
  prepare_bake || return 1
  SOURCE_URL=$(resolve_source_url)
  export SOURCE_URL
  if [[ -z "$SOURCE_URL" ]]; then
    printf 'error: set GITHUB_REPOSITORY or SOURCE_URL to label org.opencontainers.image.source\n' >&2
    return 1
  fi
  pack_plugins || return 1
  bake_auth_args
  docker buildx bake --load -f docker-bake.hcl "${BAKE_AUTH[@]}" default
  backend_image=$(image_ref backend "$TAG")
  frontend_image=$(image_ref frontend "$TAG")
  printf 'built %s and %s\n' "$backend_image" "$frontend_image"
}

# Bake the backend-development target and run TEST_COMMAND inside it, so test
# code never reaches the production images `build` tagged.
test() {
  if [[ -z "${TEST_COMMAND:-}" ]]; then
    printf 'TEST_COMMAND unset; skipping test\n'
    return 0
  fi
  prepare_bake || return 1
  SOURCE_URL=$(resolve_source_url)
  export SOURCE_URL
  bake_auth_args
  docker buildx bake --load -f docker-bake.hcl "${BAKE_AUTH[@]}" backend-test
  # TEST_COMMAND is an arbitrary shell command, not the image entrypoint.
  docker run --rm --entrypoint sh docs-backend-development:latest -c "$TEST_COMMAND"
}

# Postgres is the only datastore Docs needs at runtime (DB_HOST=postgresql,
# the fork's own dev compose name); the frontend nginx refuses to start
# without FRAME_ANCESTORS_URL. The backend runs the Base config: Production
# force-redirects plain http (breaking nginx's auth subrequest) and
# Development imports packages the production image does not install.
# The compose file's `checks` service owns the assertions; smoke just runs
# the stack and propagates the checks service's exit code.
smoke() {
  local tag
  load_env
  DOCS_SHA=$(resolve_docs_sha "$DOCS_REPOSITORY" "$DOCS_VERSION") || return 1
  tag=$(compute_tag "$DOCS_VERSION" "$DOCS_SHA" "$NAME" "$BACKEND_PLUGINS" "$FRONTEND_PLUGINS")
  DOCS_BACKEND_IMAGE=$(image_ref backend "$tag")
  DOCS_FRONTEND_IMAGE=$(image_ref frontend "$tag")
  export DOCS_BACKEND_IMAGE DOCS_FRONTEND_IMAGE THIRD_PARTY_APPS="${PLUGIN_APPS// /,}"
  export SMOKE_BACKEND_PORT="${SMOKE_BACKEND_PORT:-8072}" SMOKE_FRONTEND_PORT="${SMOKE_FRONTEND_PORT:-3001}"
  trap 'docker compose -f docker/smoke-compose.yml down -v >/dev/null 2>&1 || true' EXIT
  docker compose -f docker/smoke-compose.yml up --exit-code-from checks
}

# Pushes image $1. With PUSH_MANIFEST set, it also sets the caller's
# pushed_digest to the digest docker push reports for its tag, the one the
# registry now serves, and fails without one.
push_image() {
  local image=$1 tag=${1##*:} log
  if [[ -z "${PUSH_MANIFEST:-}" ]]; then
    docker push "$image" || { registry_login_hint "$REGISTRY" >&2; return 1; }
    return
  fi
  log=$(mktemp) || return 1
  if ! docker push "$image" | tee "$log"; then
    rm -f "$log"
    registry_login_hint "$REGISTRY" >&2
    return 1
  fi
  pushed_digest=$(sed -n "s/^${tag//./\\.}: digest: \(sha256:[0-9a-f]\{64\}\) size: [0-9]*\$/\1/p" "$log")
  rm -f "$log"
  if [[ ! $pushed_digest =~ ^sha256:[0-9a-f]{64}$ ]]; then
    printf 'error: docker push reported no single digest for %s\n' "$image" >&2
    return 1
  fi
}

# The registry comes from REGISTRY, else from builder.yaml, so an empty one can
# only be refused once the file is read. The password goes to docker login on
# stdin, never on an argument list or into any file.
push() {
  local backend_image frontend_image backend_digest frontend_digest pushed_digest='' manifest_target
  # Both variables log in; neither assumes `docker login` was already done by
  # hand (the token then never enters the environment); one alone is a mistake.
  if [[ -n "${REGISTRY_USERNAME:-}" && -z "${REGISTRY_PASSWORD:-}" ]] ||
    [[ -z "${REGISTRY_USERNAME:-}" && -n "${REGISTRY_PASSWORD:-}" ]]; then
    printf 'error: set both REGISTRY_USERNAME and REGISTRY_PASSWORD, or neither to use the docker login already done for the registry\n' >&2
    return 1
  fi
  prepare_bake || return 1
  if [[ -z "$REGISTRY" ]]; then
    printf 'error: no registry; set "registry" in %s or export REGISTRY=ghcr.io/<owner> to push\n' "$CONFIG_FILE" >&2
    return 1
  fi
  # A local plugin packs from an unversioned folder, so the image cannot be
  # reproduced later; refuse before login, which an unreleased but pinned
  # Docs SHA does not trigger.
  if [[ -n "$LOCAL_PLUGINS" ]]; then
    printf 'error: refusing to push a build containing local plugin source(s): %s\n' "$LOCAL_PLUGINS" >&2
    return 1
  fi
  # The manifest is written after both pushes; refuse a path that cannot take
  # it before anything is published.
  if [[ -n "${PUSH_MANIFEST:-}" ]]; then
    manifest_target=$PUSH_MANIFEST
    [[ -e "$manifest_target" ]] || manifest_target=$(dirname "$manifest_target")
    if [[ -d "$PUSH_MANIFEST" || ! -w "$manifest_target" ]]; then
      printf 'error: cannot write PUSH_MANIFEST %s\n' "$PUSH_MANIFEST" >&2
      return 1
    fi
  fi
  backend_image=$(image_ref backend "$TAG")
  frontend_image=$(image_ref frontend "$TAG")
  if [[ -n "${REGISTRY_USERNAME:-}" ]]; then
    printf '%s\n' "$REGISTRY_PASSWORD" | docker login "$REGISTRY" --username "$REGISTRY_USERNAME" --password-stdin ||
      { registry_login_hint "$REGISTRY" >&2; return 1; }
  else
    printf 'no REGISTRY_USERNAME/REGISTRY_PASSWORD: using the docker login already done for %s\n' "$REGISTRY"
  fi
  printf 'pushing %s\n' "$backend_image"
  push_image "$backend_image" || return 1
  backend_digest=$pushed_digest
  printf 'pushing %s\n' "$frontend_image"
  push_image "$frontend_image" || return 1
  frontend_digest=$pushed_digest
  # build.yml attests these digests.
  if [[ -n "${PUSH_MANIFEST:-}" ]]; then
    printf '[{"kind":"backend","name":"%s","digest":"%s"},{"kind":"frontend","name":"%s","digest":"%s"}]\n' \
      "${backend_image%:*}" "$backend_digest" "${frontend_image%:*}" "$frontend_digest" >"$PUSH_MANIFEST" || return 1
  fi
  printf '\nHelm values for the pushed images:\n'
  printf 'images:\n'
  printf '  backend:\n'
  printf '    repository: %s\n' "${backend_image%:*}"
  printf '    tag: %s\n' "$TAG"
  printf '  frontend:\n'
  printf '    repository: %s\n' "${frontend_image%:*}"
  printf '    tag: %s\n' "$TAG"
}

# Dispatch only when executed, so the bats suite can source the helpers.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  case "${1:-}" in
    plan) plan ;;
    build) build ;;
    test) test ;;
    smoke) smoke ;;
    push) push ;;
    *) usage && exit 1 ;;
  esac
fi
