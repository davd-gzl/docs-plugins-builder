#!/usr/bin/env bats

# Runs from the pinned bats image, which has no docker socket and no
# network, so it reaches the pure helpers, the refusals that exit before
# any docker/git/yq call, and push against a stub docker.

setup() {
  cd "$(dirname "$BATS_TEST_DIRNAME")" || exit
  # shellcheck disable=SC1091
  source ./builder
}

@test "released, prerelease and build-metadata semver classify as semver" {
  local v
  for v in '4.2.0' '4.2.0-rc1' '4.2.0+build'; do
    run classify_docs_version "$v"
    [ "$status" -eq 0 ]
    [ "$output" == 'semver' ]
  done
}

@test "a full 40-hex commit SHA classifies as sha" {
  run classify_docs_version '0123456789abcdef0123456789abcdef01234567'
  [ "$status" -eq 0 ]
  [ "$output" == 'sha' ]
}

@test "anything else is refused, naming the offending value" {
  run classify_docs_version 'not-a-version'
  [ "$status" -eq 1 ]
  [[ "$output" == *'not-a-version'* ]]
}

@test "exact pins (==version, @version, URL) are accepted; the first unversioned one is refused and named" {
  run validate_plugin_pins 'docs-plugin-lti==0.1.0 docs-plugin-lti@0.1.0 @workspacecommons/docs-plugin-lti@0.1.0 https://example.com/docs-plugin-lti.tar.gz'
  [ "$status" -eq 0 ]
  run validate_plugin_pins ''
  [ "$status" -eq 0 ]
  run validate_plugin_pins 'docs-plugin-lti==0.1.0 docs-plugin-foo'
  [ "$status" -eq 1 ]
  [[ "$output" == *'docs-plugin-foo'* ]]
}

@test "classify_plugin_entry tells a bare published specifier, a git map and a path map apart" {
  run classify_plugin_entry 'docs-plugin-lti==0.1.0'
  [ "$status" -eq 0 ]
  [ "$output" == 'published' ]
  run classify_plugin_entry '{"git":"https://github.com/org/docs-plugin.git","ref":"main","subdirectory":"plugins/lti"}'
  [ "$status" -eq 0 ]
  [ "$output" == 'git' ]
  run classify_plugin_entry '{"path":"../local-plugin","subdirectory":"packages/lti"}'
  [ "$status" -eq 0 ]
  [ "$output" == 'local' ]
}

@test "classify_plugin_entry refuses an entry carrying both git and path, or neither, naming it" {
  run classify_plugin_entry '{"git":"https://github.com/org/docs-plugin.git","path":"../local-plugin"}'
  [ "$status" -eq 1 ]
  [[ "$output" == *'both a git and a path key'* ]]
  [[ "$output" == *'docs-plugin.git'* ]]
  run classify_plugin_entry '{"ref":"main","subdirectory":"plugins/lti"}'
  [ "$status" -eq 1 ]
  [[ "$output" == *'neither a pinned specifier nor a git or path map'* ]]
  [[ "$output" == *'"ref":"main"'* ]]
}

@test "compute_tag builds the content-hash tag, matching a sha256 of SHA plus both plugin lists" {
  local docs_sha='1111111111111111111111111111111111111111'
  local backend='docs-plugin-lti==0.1.0'
  local frontend='@workspacecommons/docs-plugin-lti@0.1.0'
  local expected
  expected=$(printf '%s%s%s' "$docs_sha" "$backend" "$frontend" | sha256sum | cut -c1-8)
  run compute_tag '4.2.0' "$docs_sha" 'lti' "$backend" "$frontend"
  [ "$status" -eq 0 ]
  [ "$output" == "4.2.0-lti-$expected" ]
}

@test "compute_tag renders build metadata with an underscore instead of '+' in the version part" {
  local docs_sha='1111111111111111111111111111111111111111'
  local backend='docs-plugin-lti==0.1.0'
  local frontend='@workspacecommons/docs-plugin-lti@0.1.0'
  local expected
  expected=$(printf '%s%s%s' "$docs_sha" "$backend" "$frontend" | sha256sum | cut -c1-8)
  run compute_tag '4.2.0+build' "$docs_sha" 'lti' "$backend" "$frontend"
  [ "$status" -eq 0 ]
  [ "$output" == "4.2.0_build-lti-$expected" ]
}

@test "compute_tag substitutes the first 7 hex of the SHA for an unreleased version" {
  local docs_sha='1111111111111111111111111111111111111111'
  local backend='docs-plugin-lti==0.1.0'
  local frontend='@workspacecommons/docs-plugin-lti@0.1.0'
  local expected
  expected=$(printf '%s%s%s' "$docs_sha" "$backend" "$frontend" | sha256sum | cut -c1-8)
  run compute_tag "$docs_sha" "$docs_sha" 'lti' "$backend" "$frontend"
  [ "$status" -eq 0 ]
  [ "$output" == "1111111-lti-$expected" ]
}

@test "classify_git_ref tells a 40-hex commit SHA (fetch path, ls-remote skipped) from a branch, tag or short SHA (ls-remote path)" {
  run classify_git_ref '0123456789abcdef0123456789abcdef01234567'
  [ "$output" == 'sha' ]
  local ref
  for ref in main v1.2.3 'feature/x' '0123456789abcdef0123456789abcdef0123456' '0123456789ABCDEF0123456789ABCDEF01234567'; do
    run classify_git_ref "$ref"
    [ "$output" == 'ref' ]
  done
}

@test "image_ref names the image after NAME, under REGISTRY when there is one" {
  REGISTRY='docker.io/someone' NAME='lti' run image_ref backend 'v1'
  [ "$output" == 'docker.io/someone/docs-lti-backend:v1' ]
  REGISTRY='' NAME='lti' run image_ref frontend 'v1'
  [ "$output" == 'docs-lti-frontend:v1' ]
}

@test "docs_org extracts the org from https, ssh and scp-style URLs" {
  run docs_org 'https://github.com/workspacecommons/docs.git'
  [ "$output" == 'workspacecommons' ]
  run docs_org 'git@github.com:workspacecommons/docs.git'
  [ "$output" == 'workspacecommons' ]
  run docs_org 'ssh://git@github.com/workspacecommons/docs.git'
  [ "$output" == 'workspacecommons' ]
}

@test "usage without arguments lists the five subcommands and never lock" {
  run ./builder
  [ "$status" -eq 1 ]
  [[ "$output" == *'plan | build | test | smoke | push'* ]]
  [[ "$output" != *lock* ]]
}

@test "an unknown subcommand, including the retired lock, is refused with usage" {
  local sub
  for sub in bogus lock 'lock --check'; do
    run ./builder "$sub"
    [ "$status" -eq 1 ]
    [[ "$output" == *'plan | build | test | smoke | push'* ]]
  done
}

@test "test is a no-op without TEST_COMMAND" {
  run env -u TEST_COMMAND ./builder test
  [ "$status" -eq 0 ]
  [[ "$output" == *'TEST_COMMAND'* ]]
  run env TEST_COMMAND='' ./builder test
  [ "$status" -eq 0 ]
}

# prepare_bake needs yq, so these two stand in for what it reads.
@test "push refuses when neither REGISTRY nor builder.yaml names a registry" {
  prepare_bake() { REGISTRY=''; LOCAL_PLUGINS=''; }
  unset REGISTRY
  run push
  [ "$status" -eq 1 ]
  [[ "$output" == *'no registry'* ]]
}

@test "push accepts a registry that only builder.yaml names" {
  prepare_bake() { REGISTRY='docker.io/someone'; LOCAL_PLUGINS='../plugin'; }
  unset REGISTRY
  run push
  [[ "$output" != *'no registry'* ]]
  [[ "$output" == *'local plugin source'* ]]
}

@test "push refuses when only one of REGISTRY_USERNAME and REGISTRY_PASSWORD is set" {
  run env -u REGISTRY_PASSWORD REGISTRY='ghcr.io/example' REGISTRY_USERNAME='someone' ./builder push
  [ "$status" -eq 1 ]
  [[ "$output" == *'set both REGISTRY_USERNAME and REGISTRY_PASSWORD, or neither'* ]]
  run env -u REGISTRY_USERNAME REGISTRY='ghcr.io/example' REGISTRY_PASSWORD='secret' ./builder push
  [ "$status" -eq 1 ]
  [[ "$output" == *'set both REGISTRY_USERNAME and REGISTRY_PASSWORD, or neither'* ]]
}

# The push tests below run against a stub docker, whose `docker push`
# prints its digest line as the real one does.
stub_push() {
  prepare_bake() { REGISTRY='registry.local:5000/example'; NAME='lti'; TAG='4.2.0-lti'; LOCAL_PLUGINS=''; }
  unset REGISTRY_USERNAME REGISTRY_PASSWORD
  export PUSH_MANIFEST="$BATS_TEST_TMPDIR/pushed.json"
  BACKEND_DIGEST="sha256:$(printf 'b%.0s' {1..64})"
  FRONTEND_DIGEST="sha256:$(printf 'f%.0s' {1..64})"
  docker() {
    printf 'The push refers to repository [%s]\n' "${2%:*}"
    case "$2" in
      *-backend:*) printf '4.2.0-lti: digest: %s size: 856\n' "$BACKEND_DIGEST" ;;
      *-frontend:*) printf '4.2.0-lti: digest: %s size: 856\n' "$FRONTEND_DIGEST" ;;
    esac
  }
}

@test "push writes each image's kind, name and pushed digest to PUSH_MANIFEST" {
  stub_push
  run push
  [ "$status" -eq 0 ]
  [ "$(cat "$PUSH_MANIFEST")" = "[{\"kind\":\"backend\",\"name\":\"registry.local:5000/example/docs-lti-backend\",\"digest\":\"$BACKEND_DIGEST\"},{\"kind\":\"frontend\",\"name\":\"registry.local:5000/example/docs-lti-frontend\",\"digest\":\"$FRONTEND_DIGEST\"}]" ]
}

@test "push fails and writes no PUSH_MANIFEST when docker push reports no digest" {
  stub_push
  FRONTEND_DIGEST='sha256:short'
  run push
  [ "$status" -eq 1 ]
  [[ "$output" == *'docker push reported no single digest for registry.local:5000/example/docs-lti-frontend:4.2.0-lti'* ]]
  [ ! -e "$PUSH_MANIFEST" ]
}

@test "push fails and writes no PUSH_MANIFEST when docker push reports two digests for one tag" {
  stub_push
  FRONTEND_DIGEST+=" size: 856"$'\n'"4.2.0-lti: digest: $BACKEND_DIGEST"
  run push
  [ "$status" -eq 1 ]
  [[ "$output" == *'docker push reported no single digest for registry.local:5000/example/docs-lti-frontend:4.2.0-lti'* ]]
  [ ! -e "$PUSH_MANIFEST" ]
}

@test "push fails before docker push when PUSH_MANIFEST is set and no temp file can be made" {
  stub_push
  export TMPDIR="$BATS_TEST_TMPDIR/missing"
  docker() { printf 'docker called\n'; }
  run push
  [ "$status" -eq 1 ]
  [[ "$output" != *'docker called'* ]]
  [ ! -e "$PUSH_MANIFEST" ]
}

# Without PUSH_MANIFEST, docker push writes to the terminal and needs no
# temporary file, as before the digest was recorded.
@test "push without PUSH_MANIFEST succeeds whatever docker push prints, with no temp dir" {
  stub_push
  unset PUSH_MANIFEST
  export TMPDIR="$BATS_TEST_TMPDIR/missing"
  docker() { printf 'pushed\n'; }
  run push
  [ "$status" -eq 0 ]
  [[ "$output" == *'Helm values for the pushed images'* ]]
}

# Under `if`, set -e is off, so only push's own return stops it.
@test "push returns 1 and prints no Helm values when PUSH_MANIFEST cannot be written, even under if" {
  stub_push
  export PUSH_MANIFEST="$BATS_TEST_TMPDIR/missing/pushed.json"
  push_in_if() { if push; then echo 'push returned 0'; else echo "push returned $?"; fi; }
  run push_in_if
  [[ "$output" == *'push returned 1'* ]]
  [[ "$output" != *'Helm values for the pushed images'* ]]
}

@test "push refuses a PUSH_MANIFEST in a missing folder, or naming a folder, before any docker push" {
  local target
  stub_push
  docker() { printf 'docker called\n'; }
  for target in "$BATS_TEST_TMPDIR/missing/pushed.json" "$BATS_TEST_TMPDIR"; do
    export PUSH_MANIFEST="$target"
    run push
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot write PUSH_MANIFEST $target"* ]]
    [[ "$output" != *'docker called'* ]]
  done
}

@test "push fails and writes no PUSH_MANIFEST when the second docker push fails" {
  stub_push
  docker() { [[ "$2" != *-frontend:* ]] && printf '4.2.0-lti: digest: %s size: 856\n' "$BACKEND_DIGEST"; }
  run push
  [ "$status" -eq 1 ]
  [[ "$output" == *'could not log in or push to registry.local:5000/example'* ]]
  [ ! -e "$PUSH_MANIFEST" ]
}

@test "resolve_source_url: GITHUB_REPOSITORY outranks SOURCE_URL, SOURCE_URL is used alone, both unset yields empty" {
  GITHUB_REPOSITORY='someorg/somefork' SOURCE_URL='https://example.com/ignored' run resolve_source_url
  [ "$output" == 'https://github.com/someorg/somefork' ]
  unset GITHUB_REPOSITORY
  SOURCE_URL='https://example.com/fork' run resolve_source_url
  [ "$output" == 'https://example.com/fork' ]
  unset SOURCE_URL
  run resolve_source_url
  [ "$output" == '' ]
}

@test "a missing builder.yaml is refused before any yq or git call" {
  export BUILDER_YAML="$BATS_TEST_TMPDIR/missing.yaml"
  run ./builder plan
  [ "$status" -eq 1 ]
  [[ "$output" == *'missing.yaml not found'* ]]
}

@test "builder and each file of lib/ stay under the 400-line budget" {
  local file lines
  for file in ./builder lib/*.sh; do
    lines=$(wc -l < "$file")
    [ "$lines" -lt 400 ] || { echo "$file has $lines lines" >&2; return 1; }
  done
}

@test "no stale builder.env, builder.lock, or tests/run.sh remain at the repository root" {
  [ ! -e builder.env ]
  [ ! -e builder.lock ]
  [ ! -e tests/run.sh ]
}

@test "LICENSE is present at the repository root and is the MIT license" {
  [ -f LICENSE ]
  run head -1 LICENSE
  [ "$output" == 'MIT License' ]
}

@test "hash_local_plugin hashes tracked files, ignoring .git/node_modules, stable across runs, changing when content changes" {
  local plugin="$BATS_TEST_TMPDIR/plugin" first second
  mkdir -p "$plugin/sub" "$plugin/.git" "$plugin/node_modules"
  echo 'hello' > "$plugin/a.txt"
  echo 'world' > "$plugin/sub/b.txt"
  echo 'ref: refs/heads/main' > "$plugin/.git/HEAD"
  echo 'console.log(1)' > "$plugin/node_modules/x.js"
  CONFIG_FILE="$BATS_TEST_TMPDIR/builder.yaml"

  run hash_local_plugin plugin
  [ "$status" -eq 0 ]
  first="$output"
  run hash_local_plugin plugin
  [ "$status" -eq 0 ]
  [ "$output" == "$first" ]

  echo 'changed under .git and node_modules' > "$plugin/.git/HEAD"
  echo 'changed too' > "$plugin/node_modules/x.js"
  run hash_local_plugin plugin
  [ "$status" -eq 0 ]
  [ "$output" == "$first" ]

  echo 'hello, changed' > "$plugin/a.txt"
  run hash_local_plugin plugin
  [ "$status" -eq 0 ]
  second="$output"
  [ "$second" != "$first" ]
}

@test "hash_local_plugin with a subdirectory hashes only that subtree, differing from the whole folder's hash" {
  local plugin="$BATS_TEST_TMPDIR/plugin-sub" whole sub
  mkdir -p "$plugin/sub"
  echo 'hello' > "$plugin/a.txt"
  echo 'world' > "$plugin/sub/b.txt"
  CONFIG_FILE="$BATS_TEST_TMPDIR/builder.yaml"

  run hash_local_plugin plugin-sub
  [ "$status" -eq 0 ]
  whole="$output"
  run hash_local_plugin plugin-sub sub
  [ "$status" -eq 0 ]
  sub="$output"
  [ "$sub" != "$whole" ]
}

@test "hash_local_plugin refuses an empty path or a folder that does not exist, naming it" {
  CONFIG_FILE="$BATS_TEST_TMPDIR/builder.yaml"
  run hash_local_plugin ''
  [ "$status" -eq 1 ]
  [[ "$output" == *'empty path'* ]]
  run hash_local_plugin 'does-not-exist'
  [ "$status" -eq 1 ]
  [[ "$output" == *'does-not-exist'* ]]
}

@test "compute_tag changes when a resolved git plugin token's <url>@<sha>#<subdirectory> SHA changes" {
  local docs_sha='1111111111111111111111111111111111111111'
  local backend_before='docs-plugin-lti==0.1.0 https://github.com/org/docs-plugin.git@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa#plugins/lti'
  local backend_after='docs-plugin-lti==0.1.0 https://github.com/org/docs-plugin.git@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb#plugins/lti'
  local frontend='@workspacecommons/docs-plugin-lti@0.1.0'
  local tag_before tag_after
  run compute_tag '4.2.0' "$docs_sha" 'lti' "$backend_before" "$frontend"
  [ "$status" -eq 0 ]
  tag_before="$output"
  run compute_tag '4.2.0' "$docs_sha" 'lti' "$backend_after" "$frontend"
  [ "$status" -eq 0 ]
  tag_after="$output"
  [ "$tag_before" != "$tag_after" ]
  run compute_tag '4.2.0' "$docs_sha" 'lti' "$backend_before" "$frontend"
  [ "$output" == "$tag_before" ]
}

@test "compute_tag matches the README's worked example (published pins, an unreleased Docs commit)" {
  run compute_tag add4014204415bf85172fc469154f12e556c0abe add4014204415bf85172fc469154f12e556c0abe lti \
    'docs-plugin-lti==0.1.0' '@workspacecommons/docs-plugin-lti@0.1.0'
  [ "$status" -eq 0 ]
  [ "$output" == 'add4014-lti-929ca8e5' ]
}

@test "local_plugin_path uses an absolute path as it is and resolves a relative one against builder.yaml" {
  local dir="$BATS_TEST_TMPDIR/plugins/lti"
  mkdir -p "$dir/backend"
  CONFIG_FILE="$BATS_TEST_TMPDIR/builder.yaml" run local_plugin_path "$dir" backend
  [ "$status" -eq 0 ]
  [ "$output" == "$dir/backend" ]
  CONFIG_FILE="$BATS_TEST_TMPDIR/builder.yaml" run local_plugin_path "plugins/lti" backend
  [ "$status" -eq 0 ]
  [ "$output" == "$BATS_TEST_TMPDIR/plugins/lti/backend" ]
}

@test "bake_auth_args forwards ssh for an ssh Docs URL and passes GIT_AUTH_TOKEN as a secret, and adds nothing otherwise" {
  DOCS_REPOSITORY='https://github.com/org/docs.git' bake_auth_args
  [ "${#BAKE_AUTH[@]}" -eq 0 ]
  DOCS_REPOSITORY='git@github.com:org/docs.git' bake_auth_args
  [ "${BAKE_AUTH[*]}" == "--set *.ssh=default" ]
  DOCS_REPOSITORY='https://github.com/org/docs.git' GIT_AUTH_TOKEN='x' bake_auth_args
  [ "${BAKE_AUTH[*]}" == "--set *.secrets=id=GIT_AUTH_TOKEN,env=GIT_AUTH_TOKEN" ]
}

@test "registry_login_hint names both ways to authenticate and the registry host" {
  run registry_login_hint ghcr.io/workspacecommons
  [ "$status" -eq 0 ]
  [[ "$output" == *'docker login ghcr.io'* ]]
  [[ "$output" == *'REGISTRY_USERNAME and REGISTRY_PASSWORD'* ]]
  [[ "$output" == *'write:packages'* ]]
}
