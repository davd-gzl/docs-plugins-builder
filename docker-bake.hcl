# Every value below is exported by ./builder; tag, hash and label-value
# computation stays in the script, so the bake file contains none of it.
variable "DOCS_REPOSITORY" {}
variable "DOCS_SHA" {}
variable "BACKEND_PLUGINS" {}
variable "FRONTEND_PLUGINS" {}
variable "REGISTRY" {}
variable "TAG" {}
variable "VERSION" {}
variable "SOURCE_URL" {}
variable "UNRELEASED" {}
variable "LOCAL_PLUGINS" {}
variable "NAME" {}

# The plugin-list label keys embed the Docs repository owner (the <org> in
# com.<org>.backend-plugins), accepting the same https://, ssh:// and
# scp-like URL forms docs_org handles in ./builder.
function "docs_org" {
  params = [url]
  result = element(
    split(
      "/",
      replace(
        element(
          split("@", trimprefix(trimprefix(url, "https://"), "ssh://")),
          length(split("@", trimprefix(trimprefix(url, "https://"), "ssh://"))) - 1,
        ),
        ":",
        "/",
      ),
    ),
    1,
  )
}

group "default" {
  targets = ["backend", "frontend"]
}

target "backend" {
  context = "${DOCS_REPOSITORY}#${DOCS_SHA}"
  target  = "backend-production"
  # Named build context the Docs Dockerfiles' plugin stage consumes; ./builder
  # build drops the packed wheels and tarballs into .builder/plugins/ first.
  contexts = {
    plugins = ".builder/plugins/"
  }
  args = {
    DOCS_BACKEND_PLUGINS = "${BACKEND_PLUGINS}"
  }
  tags = ["${REGISTRY}${REGISTRY != "" ? "/" : ""}docs-${NAME}-backend:${TAG}"]
  labels = merge({
    "org.opencontainers.image.source"   = "${SOURCE_URL}"
    "org.opencontainers.image.version"  = "${TAG}"
    "org.opencontainers.image.revision" = "${DOCS_SHA}"
    "com.${docs_org(DOCS_REPOSITORY)}.backend-plugins"  = "${BACKEND_PLUGINS}"
    "com.${docs_org(DOCS_REPOSITORY)}.frontend-plugins" = "${FRONTEND_PLUGINS}"
  }, UNRELEASED != "" ? { "unreleased" = "true" } : {},
  LOCAL_PLUGINS != "" ? { "local-plugins" = "true" } : {})
}

# Docs keeps a separate frontend Dockerfile; the backend uses the root one.
target "frontend" {
  context    = "${DOCS_REPOSITORY}#${DOCS_SHA}"
  dockerfile = "src/frontend/Dockerfile"
  target     = "frontend-production"
  contexts = {
    plugins = ".builder/plugins/"
  }
  args = {
    DOCS_FRONTEND_PLUGINS = "${FRONTEND_PLUGINS}"
  }
  tags = ["${REGISTRY}${REGISTRY != "" ? "/" : ""}docs-${NAME}-frontend:${TAG}"]
  labels = merge({
    "org.opencontainers.image.source"   = "${SOURCE_URL}"
    "org.opencontainers.image.version"  = "${TAG}"
    "org.opencontainers.image.revision" = "${DOCS_SHA}"
    "com.${docs_org(DOCS_REPOSITORY)}.backend-plugins"  = "${BACKEND_PLUGINS}"
    "com.${docs_org(DOCS_REPOSITORY)}.frontend-plugins" = "${FRONTEND_PLUGINS}"
  }, UNRELEASED != "" ? { "unreleased" = "true" } : {},
  LOCAL_PLUGINS != "" ? { "local-plugins" = "true" } : {})
}

# ./builder test needs the same context and plugins as the production
# backend, but a dev target with a fixed tag no production name collides with.
target "backend-test" {
  inherits = ["backend"]
  target   = "backend-development"
  tags     = ["docs-backend-development:latest"]
  # `test` never packs plugins, so drop the inherited plugins context rather
  # than let buildx demand a folder no build run created.
  contexts = {
    plugins = ""
  }
}
