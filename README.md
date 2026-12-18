# docs-plugins-builder

Builds, verifies and publishes two Docker images — `docs-<name>-backend` and
`docs-<name>-frontend` — that bundle a pinned version of La Suite Docs with an exact,
pinned set of backend (pip) and frontend (npm) plugins, then pushes them to a
container registry. The repository is meant to be forked: a fork edits
`builder.yaml`, and everything else follows from it.

## How it works

- `builder.yaml` declares the composition: the Docs repository and version,
  the two plugin lists, the Django app names and the registry. It is the only
  file a fork edits.
- `builder` reads that file through `yq` (run from a pinned Docker image, so a
  fork needs no install beyond Docker), resolves the Docs version and each git
  plugin `ref` to a commit SHA and hashes local plugin folders on every run,
  and exports everything the build needs.
- `docker-bake.hcl` declares the builds: `backend` (root `Dockerfile`, target
  `backend-production`) and `frontend` (`src/frontend/Dockerfile`, target
  `frontend-production`), both from the remote context `<repo>#<sha>` (Docs is
  never cloned), plus a `backend-test` development target. It computes nothing;
  every value arrives as an exported variable.
- `smoke` brings the two built production images up with a `checks` service
  that asserts the plugin apps are actually served, then tears the stack down.
- `push` publishes exactly the two images `smoke` just verified.
- Renovate proposes bumps of the Docs version and of each published plugin
  pin as isolated pull requests that touch only `builder.yaml`.

## The plugin system is experimental

Docs' plugin system is experimental. A plugin is third-party code bundled into
the image at build time — pip packages installed into the backend image, npm
packages built into the frontend image — and it runs with the same privileges
as Docs itself. Plugins declare the Docs versions they support in their own
metadata, but that declaration is not checked here: an incompatible Docs/plugin
combination is caught by `smoke` at runtime, not earlier. See the draft notice
in [Docs' `documentation/third-party-apps.md`](https://github.com/workspacecommons/docs/blob/main/documentation/third-party-apps.md).

## `builder.yaml`

```yaml
name: lti                     # name of this image set, lowercase [a-z0-9-]
docs:
  repository: https://github.com/workspacecommons/docs.git
  # A released Docs version (semver such as 4.2.0, resolved from the git tag
  # v4.2.0). TEMPORARY: until the plugin system is released, a full commit
  # SHA (40 hex characters) is accepted and builds that unreleased commit.
  version: add4014204415bf85172fc469154f12e556c0abe
plugins:
  backend:                    # pip plugins, one entry per line
    - docs-plugin-lti==0.1.0
  frontend:                   # npm plugins, one entry per line
    - "@workspacecommons/docs-plugin-lti@0.1.0"
apps: [lti]                   # django app names, used by `smoke`
registry:                     # e.g. ghcr.io/<lowercase-owner>; REGISTRY env wins
```

The three plugin entry forms, mixed freely within the same list:

```yaml
plugins:
  backend:
    - docs-plugin-lti==0.1.0                       # published pin
    - git: https://github.com/org/docs-plugin.git  # git source
      ref: main                                    # branch, tag or SHA
      subdirectory: backend                        # optional
    - path: ../local-plugin                        # folder, relative to this file
      subdirectory: packages/lti                   # optional
  frontend:
    - "@workspacecommons/docs-plugin-lti@0.1.0"
    - git: https://github.com/org/docs-plugin.git
      ref: v1.2.0
      subdirectory: frontend
```

- `name` is embedded in the image tag (see below).
- `docs.repository` is any git URL; `docs.version` is a released semver
  (`x.y.z[-pre][+build]`, resolved from the peeled tag `v<version>`) or,
  temporarily, a 40-hex commit SHA.
- A plugin entry is one of three forms: a **published** specifier — a string
  such as `docs-plugin-lti==0.1.0` (pip) or
  `"@workspacecommons/docs-plugin-lti@0.1.0"` (npm), or a URL; a **git
  source** — a `git` URL, a `ref` (branch, tag or full commit SHA) and an
  optional `subdirectory`; or a **local source** — a `path` to a folder,
  relative to this file, and an optional `subdirectory`.
- Only published specifiers must pin exact content (`==x.y.z`, `@x.y.z`, or a
  URL); an unpinned one is refused, naming the first offender. A git or local
  entry deliberately carries no version string: its pin is the commit SHA its
  `ref` resolves to on every run, or a hash of its folder's tracked files
  (`git` and `node_modules` excluded), and the image tag covers both.
- `build` packs each git or local entry into `.builder/plugins/` (gitignored,
  recreated on every run) in throwaway `node`/`python` containers — neither
  npm nor pip is installed on the host — running `npm pack` (which executes
  the package's own `prepack` script and yields a package that must already
  ship transpiled JavaScript, since Docs does not compile plugins) or
  `pip wheel --no-deps`. Published specifiers pass through unchanged and reach
  the Docs build joined with the packed files.
- `apps` lists the Django app names `smoke` must find served.
- `registry` can stay empty; the `REGISTRY` environment variable wins whenever
  both are set, and `BUILDER_YAML` points `builder` at an alternate config
  file.

### A private Docs repository

BuildKit fetches the git context of Docs itself, without the credentials your
`git` uses, so a private `docs.repository` needs its own. Either export
`GIT_AUTH_TOKEN` (a token that can read the repository; `build` and `test` hand
it to BuildKit as a secret, never as an argument or a file), or write the ssh
form `git@github.com:<org>/docs.git` and load your ssh agent (`ssh-add -l`
lists the keys it holds): `build` then forwards the agent.

## Commands

`./builder {plan | build | test | smoke | push}` (no arguments prints this
usage). Every subcommand that acts needs a Docker installation;
`plan`/`build`/`smoke` also need network access to `docs.repository`.

- **`plan`** — preview without building. Resolves the Docs SHA and every git
  plugin ref, prints both image names/tags and both plugin lists — published
  specifiers as written, git sources as `<url>@<sha>#<subdirectory>` and
  local sources as their folder-content hash, so the tag is exact without
  packing anything (with a warning when Docs is an unreleased SHA) — then
  runs `docker buildx bake --print` so you can review the resolved build
  arguments and labels.
- **`build`** — resolves the same inputs, packs every git and local plugin
  entry into `.builder/plugins/` (wiped first) in throwaway `node`/`python`
  containers, then runs `docker buildx bake --load` on the `default` group,
  producing `docs-<name>-backend:<tag>` and `docs-<name>-frontend:<tag>`. The
  `org.opencontainers.image.source` label needs `GITHUB_REPOSITORY`
  (owner/repo, as GitHub CI sets it) or `SOURCE_URL`; `build` refuses to
  start when neither is set.
- **`test`** — optional. With `TEST_COMMAND` set, bakes the `backend-test`
  target (`backend-development`, same plugins) and runs the command inside
  that image. Unset or empty, it prints a message and exits 0 — test code
  never reaches the production images.
- **`smoke`** — black-box check of the production images `build` produced,
  by default on host ports 8072 (backend) and 3001 (frontend). It brings the
  compose stack (`docker/smoke-compose.yml`) up — backend on Postgres, nginx
  frontend — and the stack's `checks` service asserts that `apps` appears in
  `/api/v1.0/config/`'s `FEATURES` list and that the frontend serves
  `/apps/<app>/` for each. `checks` boots the baked backend image
  itself, so it can also apply its migrations against the stack's fresh,
  throwaway Postgres and then assert `migrate --check` and
  `makemigrations --check --dry-run`: a Docs commit or plugin whose models
  have drifted from its bundled migrations fails the smoke run instead of
  the next deploy. The stack is always torn down, success or failure.
  Plugin runtime settings can be passed via `docker/plugins.env` (gitignored;
  `SMOKE_PLUGINS_ENV_FILE` overrides the path).
- **`push`** — logs in to the registry with `REGISTRY_USERNAME` and
  `REGISTRY_PASSWORD` (read from the environment only, never from a file) when
  both are set, or uses the `docker login` you already did by hand when neither
  is, and pushes the exact two images `smoke` just verified, then prints a Helm
  values snippet for them. Refuses when neither `REGISTRY` nor `builder.yaml`
  names a registry, or when only one of the two credentials is set, and refuses — before `docker login` —
  a build containing a local plugin source, naming the offending `path`s: a
  folder's content cannot be reproduced later. That refusal is separate from
  the unreleased-Docs-SHA state, which only labels the images
  `unreleased=true` and never blocks a push. With `PUSH_MANIFEST` naming a
  file, it also writes each image's name and pushed digest there as JSON,
  which `build.yml` attests.

## Image names and tags

Images are named `<REGISTRY>/docs-<name>-backend` and
`<REGISTRY>/docs-<name>-frontend` (no prefix when `REGISTRY` is empty), so each
image set owns exactly two registry repositories. The tag is computed from
the build inputs, so a rebuild of the same inputs pushes under the same tag:

- `<hash>` = first 8 hex characters of `sha256(DOCS_SHA + BACKEND_PLUGINS +
  FRONTEND_PLUGINS)`, each list entry contributing its resolved form: a
  published specifier as written, a git source as
  `<url>@<sha>#<subdirectory>` (its `ref` resolved to a full SHA on every
  run) and a local source as a sha256 of its folder's tracked files (sorted,
  `.git` and `node_modules` excluded). Because these are the same resolved
  lists `plan` prints, the tag is exact without a pack run.
- Released semver: `<version>-<name>-<hash>`, with `+` replaced by `_`
  (Docker tags forbid `+`), e.g. `4.2.0-lti-3f9a1c2e`.
- Unreleased SHA: `<first 7 hex of SHA>-<name>-<hash>`, e.g.
  `add4014-lti-3f9a1c2e`.
- A moved Docs tag, a moved git `ref` (a new SHA), an edited published pin,
  or a changed file in a local folder all change the hash, producing a new
  tag instead of silently reusing an old image.

Worked example from the seed `builder.yaml` (name `lti`, backend
`docs-plugin-lti==0.1.0`, frontend `@workspacecommons/docs-plugin-lti@0.1.0`,
Docs commit `add4014204415bf85172fc469154f12e556c0abe`):

- `DOCS_SHA` = `add4014204415bf85172fc469154f12e556c0abe`
- `hash` = `929ca8e5`
- tag = `add4014-lti-929ca8e5`
- images = `docs-lti-backend:add4014-lti-929ca8e5` and
  `docs-lti-frontend:add4014-lti-929ca8e5`

Once a released Docs version is set (say `4.2.0`), the same plugins give
`4.2.0-lti-<hash>` where `<hash>` follows from the SHA `v4.2.0` resolved that
run.

The build arguments `DOCS_BACKEND_PLUGINS` and `DOCS_FRONTEND_PLUGINS` carry
the plugin lists space-joined, and the images carry OCI labels: `source`
(`GITHUB_REPOSITORY` wins over `SOURCE_URL` — GHCR links the package to that
repository), `version` (the tag), `revision` (the Docs SHA), the two
plugin-list labels `com.<org>.backend-plugins`/`com.<org>.frontend-plugins`
(`<org>` from the Docs repository URL), `unreleased=true` when
`docs.version` is a SHA, and `local-plugins=true` when either list has a
local source.

## Forking and publishing

1. Fork this repository.
2. In your fork, edit `builder.yaml`: your Docs repository (or keep the
   default), the Docs version, your plugin entries and the `apps` they add.
   `registry` can stay empty.
3. Verify locally: `export SOURCE_URL=https://github.com/<you>/docs-plugins-builder`
   (or set `GITHUB_REPOSITORY=<you>/docs-plugins-builder`), then
   `./builder plan` to review, `./builder build && ./builder smoke` to build
   and verify. Publish with
   `REGISTRY=ghcr.io/<you> ./builder push` after a one-time `docker login ghcr.io`
   (a token with the `write:packages` scope), or with `REGISTRY_USERNAME` and
   `REGISTRY_PASSWORD` in the environment to log in on the fly.
4. Or let CI do it: push to your fork and run the `build.yml` workflow — via
   `workflow_dispatch` on the Actions tab, a tag push, the weekly schedule, or
   `workflow_call` from another workflow. The workflow derives
   `REGISTRY=ghcr.io/<lowercase owner>`, logs in with the job's `GITHUB_TOKEN`
   and chains `test` (a no-op until a fork sets `TEST_COMMAND`) → `build` →
   `smoke` → `push`. Every push and pull request also runs `ci.yml`:
   shellcheck on `builder` and the bats suite, both from pinned Docker images.
   A workflow calling `build.yml` through `workflow_call` grants it
   `contents: read`, `packages: write`, `id-token: write` and
   `attestations: write`; without them GitHub refuses the run, on a private
   repository too. The run uses the calling repository's own `builder`: on a
   public repository, one too old to know `PUSH_MANIFEST` pushes the images,
   then fails the run before they are signed.
5. GHCR: the first push creates the `docs-<name>-backend` and
   `docs-<name>-frontend`
   packages under `ghcr.io/<owner>`. Make each one public once by hand
   (package settings → change visibility); the `source` label links the
   package page back to your fork's repository.
6. Attestations: on a public repository, `build.yml` also signs a CycloneDX
   SBOM (the packages Syft finds in each image) and a build provenance (the
   commit and run that built it), and stores both on GitHub and in GHCR
   beside the image. The copy on GitHub is public with the repository, even
   while the GHCR package is private. The frontend image holds only compiled
   files, so its SBOM lists the packages of its nginx base and none of the npm
   packages or frontend plugins built into it.
   Check the digest you deploy, since a rebuild of the same inputs moves the
   tag:
   `gh attestation verify oci://ghcr.io/<owner>/docs-<name>-backend@sha256:<digest> --repo <owner>/<repo>`;
   add `--predicate-type https://cyclonedx.org/bom` for the SBOM. Where
   your repository calls another repository's `build.yml`, also add
   `--signer-workflow <its-owner>/<its-repo>/.github/workflows/build.yml`.
   A private repository publishes without them. Images are pushed before
   they are signed: a failed `attest` job leaves them published, missing
   some or all of their records, and a frontend push that fails leaves the
   backend image published without any.

## Upgrading Docs or a plugin

- **Edit `builder.yaml` directly.** Set `docs.version` to a new semver (the
  next run resolves the tag `v<version>`) or commit SHA, and/or change a
  published pin, a git entry's `ref`, or the files of a local folder — then
  run the workflow or `build`/`smoke`/`push` locally. A new version, SHA,
  pin or folder content yields a new tag, never an overwrite.
- **Let Renovate open the bump.** Three custom regex managers propose one
  isolated pull request per dependency: `docs.version` from git tags of the
  Docs repository, backend plugins from PyPI (`name==version`) and frontend
  plugins from npm (`name@version`). A git `ref` and a local folder are none
  of Renovate's concern — neither has a version to propose.
- **Unpublished plugin.** Any specifier containing a URL is a valid pin: e.g.
  `plugins.backend: ["https://github.com/<owner>/<repo>/archive/<ref>.tar.gz"]`
  or a pip/npm tarball URL, `plugins.frontend:
  ["https://registry.npmjs.org/@scope/name/-/name-x.y.z.tgz"]`. The URL
  pin identifies exact content the same way a version pin does.

## Known limits

These are open questions in the project's spec; nothing here resolves them.

- `build` feeds the packed wheels/tarballs to both targets as a named
  `plugins` build context, but the Docs build stage that consumes it is
  owned by the upstream Docs fork: whether the Docs commit pinned in
  `builder.yaml` actually has that stage is unverified from here (the brief
  built this against a commit that does not match that pin), so a fork may
  only discover it missing at build time.
- The `yq` image and the `node`/`python` packing images
  (`mikefarah/yq:4.44.3`, `node:24-alpine`, `python:3.14.8-alpine`) are
  pinned by tag, not by digest; the packing tags follow the base tags Docs'
  own Dockerfiles build from.
- The label keys `org.opencontainers.image.revision`,
  `com.<org>.backend-plugins`, `com.<org>.frontend-plugins` and `unreleased`
  were carried over from Docs' earlier tooling and are not confirmed final.
- `docker/plugins.env` is an operator-provided fixture: `builder` treats it
  as out of scope beyond passing it to the smoke stack.

## License

MIT — see `LICENSE`.

If the login or a push fails, `./builder push` prints the two ways to fix it:
`docker login <registry>` once by hand (a token with `write:packages`), or export
`REGISTRY_USERNAME` and `REGISTRY_PASSWORD` so the builder logs in itself.
