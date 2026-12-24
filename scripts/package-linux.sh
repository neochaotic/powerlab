#!/usr/bin/env bash
# PowerLab — Linux Production Packaging
# Cross-compiles all Go services + builds frontend, then bundles a deployable
# tarball with binaries, static UI, sample configs, systemd units, and an
# install script. Tested on macOS host targeting linux/amd64 and linux/arm64.
#
# Usage:
#   ./scripts/package-linux.sh                # builds amd64
#   ./scripts/package-linux.sh arm64          # builds arm64
#   ./scripts/package-linux.sh amd64 v0.1.0   # builds amd64 with version label
set -euo pipefail

ARCH="${1:-amd64}"
VERSION="${2:-0.1.0-dev}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/dist"
STAGE="$OUT/powerlab-$VERSION-linux-$ARCH"
TARBALL="$OUT/powerlab-$VERSION-linux-$ARCH.tar.gz"

if [[ "$ARCH" != "amd64" && "$ARCH" != "arm64" ]]; then
  echo "ERROR: unsupported arch '$ARCH'. Use amd64 or arm64." >&2
  exit 1
fi

log() { echo "[powerlab-pkg] $*"; }

# ─── 1. Clean & prepare ──────────────────────────────────────────────────
log "Packaging PowerLab v$VERSION for linux/$ARCH"
rm -rf "$STAGE" "$TARBALL"
mkdir -p "$STAGE/bin" "$STAGE/conf" "$STAGE/systemd" "$STAGE/store" "$STAGE/community-catalog" "$STAGE/shell" "$STAGE/openapi"

# ─── 2. Cross-compile Go services ────────────────────────────────────────
log "Cross-compiling backend services for linux/$ARCH..."
SERVICES=(gateway app-management core user-service message-bus local-storage)

# user-service links against libpam (auth_os_pam_linux.go) when CGO is
# on. Without CGO the build picks up auth_os_pam_stub.go which routes
# users to the bcrypt SetupWizard instead — a working but less-elegant
# auth experience.
#
# CGO is enabled on amd64 because GitHub-hosted Ubuntu runners ship
# libpam0g-dev natively. arm64 cross-compile would need libpam0g-dev:arm64
# + a multi-arch apt setup that varies per Ubuntu version (different
# /etc/apt sources format on 22.04 vs 24.04+); rather than ship a
# fragile multi-arch apt dance, arm64 builds stay CGO_ENABLED=0 and
# fall back to the SetupWizard. arm64 native PAM is tracked as a
# follow-up release work item.
#
# local-storage uses bazil.org/fuse via syscall (no C linkage needed),
# so it builds with CGO off on every arch.
needs_cgo() {
  if [[ "$1" == "user-service" ]] && [[ "$ARCH" == "amd64" ]]; then
    return 0
  fi
  return 1
}

CC_FOR_CGO="${CC_FOR_CGO:-gcc}"

# Build-time version stamps injected via -ldflags. Issue #159: the old
# ldflag string was double-broken — `main.version` was the wrong target
# variable name (each main.go declares `commit` and `date`, not
# `version`) AND the `github.com/IceWhaleTech/CasaOS/common.POWERLAB_VERSION`
# path is dead after PR #151 renamed all modules to
# `github.com/neochaotic/powerlab/backend/*`. Result: every release
# binary shipped with `commit = "private build"` and the in-UI updater
# read `currentVersion = "dev"`, surfacing a permanent (and false)
# "Update available" prompt.
#
# Each ldflag below is documented inline so a future maintainer can
# confirm the target var still exists by grep'ing the codebase. If any
# `-X` target stops compiling into the binary, Go silently drops it —
# no build error, no runtime warning. The regression test at
# `scripts/check-package-linux-ldflags_test.sh` asserts the expected
# strings stay present so this class of bit-rot is caught at CI time.
GIT_COMMIT="${GIT_COMMIT:-$(cd "$ROOT" && git rev-parse --short HEAD 2>/dev/null || echo "unknown")}"
BUILD_DATE="${BUILD_DATE:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"

# `main.commit` / `main.date` — declared in every <svc>/main.go.
# `core/common.POWERLAB_VERSION` — read by /v1/powerlab/version handler.
# `core/route/v1.powerLabVersionAtCompileTime` — read by the in-UI
#   updater (currentPowerLabVersion()) to determine "current" in the
#   update-available comparison.
# `main.version` — issue #599. powerlab-mcp is the only service whose
#   main.go declares its OWN `version` var (it stamps the MCP
#   server.BuildInfo + serves /version). The linker's import path for
#   package main is literally the string `main` — fully-qualified
#   forms like `github.com/.../powerlab-mcp/main.version` silently
#   no-op (the linker can't find them; tested with `go tool nm`). So
#   we use the unqualified form. This is safe: every other service
#   that doesn't declare `var version` ignores the flag (fail-soft),
#   exactly the same way they ignore the core-specific `-X` above.
#   Distinct from the v0.5.4 mishap (#159) — there the target var
#   genuinely didn't exist anywhere. Here it exists in MCP.
# Setting all of these for every service is fine: Go silently ignores
# `-X` for vars that don't exist in a given binary, so the gateway/
# message-bus/etc. just get the `main.commit` and `main.date` ones.
LDFLAGS_VERSION_STAMP="-s -w \
  -X main.version=$VERSION \
  -X main.commit=$GIT_COMMIT \
  -X main.date=$BUILD_DATE \
  -X github.com/neochaotic/powerlab/backend/core/common.POWERLAB_VERSION=$VERSION \
  -X github.com/neochaotic/powerlab/backend/core/route/v1.powerLabVersionAtCompileTime=$VERSION"

# ─── 1.5 Build frontend FIRST, stage into the gateway embed dir ──────────
# ADR-0043: the gateway embeds the static UI via //go:embed, so the
# bundle must exist on disk BEFORE the gateway `go build` below. Build
# the frontend here, then stage ui/build into backend/gateway/web/build
# so the embed picks up the real UI (not the committed placeholder).
#
# Honour an existing ui/build/ if the caller already built it (e.g. from
# the Mac host before invoking this script in a Linux container that
# does not have a recent enough Node). Skipping the rebuild also makes
# repeated package runs much faster — but ONLY when we can prove the
# existing bundle was built for THIS version, otherwise we'd ship a
# stale UI (the v0.2.5 first-attempt bug — bundle had 0.2.0 because
# CI cached an old build). Stamp the version into the build dir and
# refuse to reuse a mismatched one.
log "Building frontend (static SPA)..."
cd "$ROOT/ui"
export POWERLAB_VERSION="$VERSION"

# L1 (defense-in-depth, v0.6.6 retro): sync ui/package.json `version`
# field with the release VERSION so the Vite fallback path (when
# POWERLAB_VERSION env is somehow lost) cannot stamp a stale literal.
npm version "$VERSION" --no-git-tag-version --allow-same-version > /dev/null 2>&1 || true

BUILD_STAMP_FILE="build/.powerlab-version"
SKIP_OK=0
if [[ "${POWERLAB_SKIP_FRONTEND_BUILD:-}" == "1" ]] && [[ -f "build/index.html" ]] && [[ -f "$BUILD_STAMP_FILE" ]] && [[ "$(cat "$BUILD_STAMP_FILE")" == "$VERSION" ]]; then
  log "  POWERLAB_SKIP_FRONTEND_BUILD=1 — reusing build for v$VERSION"
  SKIP_OK=1
elif [[ "${POWERLAB_SKIP_FRONTEND_BUILD:-}" == "1" ]] && [[ -f "build/index.html" ]]; then
  STAMP="(none)"
  [[ -f "$BUILD_STAMP_FILE" ]] && STAMP="$(cat "$BUILD_STAMP_FILE")"
  log "  POWERLAB_SKIP_FRONTEND_BUILD=1 set but stamp is $STAMP, want $VERSION — rebuilding"
elif [[ -f "build/index.html" ]] && command -v node >/dev/null && [[ "$(node --version | sed 's/^v//' | cut -d. -f1)" -lt 18 ]]; then
  log "  node $(node --version) is too old for SvelteKit — reusing existing ui/build"
  SKIP_OK=1
fi
if (( SKIP_OK == 0 )); then
  npm run build > /dev/null
  echo "$VERSION" > "$BUILD_STAMP_FILE"
fi

# L3 (defense-in-depth, v0.6.6 retro): sanity-check the built JS for
# the version literal via the dedicated check-built-ui-version.sh
# script (regression-tested in check-built-ui-version_test.sh).
bash "$ROOT/scripts/check-built-ui-version.sh" "$VERSION" "build"

# ADR-0043: stage the built UI into the gateway embed source dir so the
# gateway `go build` below embeds the real bundle. The dir is gitignored
# (only the placeholder index.html is tracked); wipe-then-copy avoids
# leaving stale files from a previous build.
log "  staging UI into gateway embed dir (ADR-0043)..."
rm -rf "$ROOT/backend/gateway/web/build"
mkdir -p "$ROOT/backend/gateway/web/build"
cp -R "$ROOT/ui/build/." "$ROOT/backend/gateway/web/build/"
cd "$ROOT"

for svc in "${SERVICES[@]}"; do
  log "  building $svc..."
  cd "$ROOT/backend/$svc"
  # codegen/ is .gitignored — regenerate from the OpenAPI specs before
  # compiling so the import paths in main.go resolve. gateway has no
  # generate directives.
  if [[ "$svc" != "gateway" ]]; then
    go generate ./... > /dev/null 2>&1 || true
  fi

  if needs_cgo "$svc"; then
    GOOS=linux GOARCH="$ARCH" CGO_ENABLED=1 CC="$CC_FOR_CGO" go build \
      -trimpath \
      -ldflags="$LDFLAGS_VERSION_STAMP" \
      -o "$STAGE/bin/powerlab-$svc" \
      .
  else
    GOOS=linux GOARCH="$ARCH" CGO_ENABLED=0 go build \
      -trimpath \
      -ldflags="$LDFLAGS_VERSION_STAMP" \
      -o "$STAGE/bin/powerlab-$svc" \
      .
  fi
done

# ─── 2.5 Build logs-cli (Sprint 14 #150 / ADR-0027) ─────────────────────
# powerlab-logs is the diagnostic survival binary — surfaces systemd
# journal, Docker container logs, and install/upgrade logs from a host
# WITHOUT depending on any running PowerLab daemon. The operator SSH's
# in and runs `powerlab-logs journal --follow` when something is on
# fire. Lean cross-compile profile (no CGO, no version-stamp ldflags).
# See backend/logs-cli/main.go.
log "  building logs-cli..."
cd "$ROOT/backend/logs-cli"
GOOS=linux GOARCH="$ARCH" CGO_ENABLED=0 go build \
  -trimpath \
  -o "$STAGE/bin/powerlab-logs" \
  .

# ─── 2.6 Build powerlab-mcp (ADR-0034 / issue #599) ─────────────────────
# powerlab-mcp is the standalone observability + MCP service. Built
# outside the SERVICES loop because: (a) the source dir is
# `backend/powerlab-mcp` (not `backend/mcp` — the loop would synthesize
# a non-existent path), (b) the binary takes `-conf` rather than `-c`,
# so the systemd unit it ships with is emitted separately further down
# (this is also why we don't add it to SERVICES — the loop's unit
# template would write the wrong ExecStart). CGO-free (pure Go); the
# `main.version` ldflag stamp lives in the shared LDFLAGS_VERSION_STAMP
# above, fully qualified so it only fires here. See
# backend/powerlab-mcp/main.go.
log "  building powerlab-mcp..."
cd "$ROOT/backend/powerlab-mcp"
GOOS=linux GOARCH="$ARCH" CGO_ENABLED=0 go build \
  -trimpath \
  -ldflags="$LDFLAGS_VERSION_STAMP" \
  -o "$STAGE/bin/powerlab-mcp" \
  .

# ─── 2.6.1 Build helper CLIs (issue #638) ───────────────────────────────
# powerlab-mcp-validate (cmd/validate) and powerlab-mcp-smoke (cmd/smoke)
# are operator-facing entry points documented in the README "30-second
# smoke test" and the operator quickstart. Before issue #638 they were
# `go run`-only — the source compiled in CI but no binary shipped. A
# fresh `install.sh` left /usr/bin/powerlab-mcp present and the helper
# paths missing, so the documented commands failed with "No such file or
# directory". Both are pure-Go (no CGO), so they cross-compile on every
# arch with the same envelope as the main daemon. We reuse
# $LDFLAGS_VERSION_STAMP so `powerlab-mcp-validate -version` /
# `powerlab-mcp-smoke -version` (when those flags are added) stay
# locked to the same VERSION as the daemon. The unqualified
# `-X main.version=...` is harmless: cmd/validate and cmd/smoke don't
# declare `var version` either, so Go fail-softs the flag on them — same
# safe pattern as the other services in $SERVICES.
#
# Install location: $STAGE/bin/. install.sh's wildcard
# `install -m 0755 "$HERE/bin/powerlab-"* /usr/bin/` automatically
# stages them to /usr/bin/powerlab-mcp-validate +
# /usr/bin/powerlab-mcp-smoke — operator PATH, alongside the main binary.
log "  building powerlab-mcp-validate (cmd/validate)..."
cd "$ROOT/backend/powerlab-mcp/cmd/validate"
GOOS=linux GOARCH="$ARCH" CGO_ENABLED=0 go build \
  -trimpath \
  -ldflags="$LDFLAGS_VERSION_STAMP" \
  -o "$STAGE/bin/powerlab-mcp-validate" \
  .

log "  building powerlab-mcp-smoke (cmd/smoke)..."
cd "$ROOT/backend/powerlab-mcp/cmd/smoke"
GOOS=linux GOARCH="$ARCH" CGO_ENABLED=0 go build \
  -trimpath \
  -ldflags="$LDFLAGS_VERSION_STAMP" \
  -o "$STAGE/bin/powerlab-mcp-smoke" \
  .

# ─── 2.7 Stage OpenAPI specs for docs:// (ADR-0044) ─────────────────────
# powerlab-mcp's docs://api resource serves the OpenAPI specs of every
# PowerLab service as MCP resources — the agent self-discovers the API
# surface without us hand-coding tools. The MCP binary reads them at
# runtime from cfg.OpenAPIDir (default /usr/share/powerlab/openapi/).
# install.sh lays them down there from this staged directory.
#
# Each service publishes its canonical spec at backend/<svc>/api/<svc>/
# openapi.yaml — copy each into $STAGE/openapi/<svc>.yaml. A missing
# upstream spec is logged but not fatal: a future service that hasn't
# published a spec yet shouldn't break the release.
log "Staging OpenAPI specs for docs://api (ADR-0044)..."
OPENAPI_SERVICES=(gateway core app-management user-service message-bus local-storage)
for svc in "${OPENAPI_SERVICES[@]}"; do
  src="$ROOT/backend/$svc/api/$svc/openapi.yaml"
  if [[ -f "$src" ]]; then
    cp "$src" "$STAGE/openapi/$svc.yaml"
    log "  staged $svc.yaml ($(wc -c < "$src" | tr -d ' ') bytes)"
  else
    log "  WARN: $src missing — docs://api/$svc will be unavailable until the spec is published"
  fi
done

# ─── 2.5 (docs concepts) ────────────────────────────────────────────────
# powerlab-mcp's docs://concepts/{name} resource serves PowerLab's
# mkdocs concept files (compose-conventions, security-model, glossary,
# etc.) as MCP resources, and the compose_authoring MCP Prompt bundles
# compose-conventions.md directly. The MCP binary reads them at runtime
# from cfg.ConceptsDir (default /usr/share/powerlab/docs/concepts/).
# ADR-0048 packaging requirement.
log "Staging concept docs for docs://concepts and compose_authoring (ADR-0048)..."
mkdir -p "$STAGE/docs/concepts"
if [[ -d "$ROOT/docs/concepts" ]]; then
  for md in "$ROOT/docs/concepts"/*.md; do
    [[ -f "$md" ]] || continue
    cp "$md" "$STAGE/docs/concepts/$(basename "$md")"
    log "  staged $(basename "$md") ($(wc -c < "$md" | tr -d ' ') bytes)"
  done
else
  log "  WARN: $ROOT/docs/concepts missing — docs://concepts/index will be empty until staged"
fi

# ─── 3. (frontend) ───────────────────────────────────────────────────────
# ADR-0043 phase 3: the UI is embedded in the gateway binary (staged into
# the embed dir at step 1.5), so the tarball no longer ships a separate
# www/ directory. The installer removes any stale /usr/share/powerlab/www
# from a prior www-model install so the upgraded gateway serves its
# embedded copy, not a leftover bundle (version-skew prevention).

# ─── 3.4. Bundle shell helpers ───────────────────────────────────────────
# Shell helpers shipped under /usr/share/powerlab/shell on the target.
# Currently:
#   - local-storage-helper.sh — USB/SD auto-mount lifecycle (#464,
#     audit doc docs/audits/usb-sd-automount-gap-2026-05-17.md)
# Sourced by backend/local-storage/service/{usb,disk}.go via
# `source $ShellPath/local-storage-helper.sh ; FUNC args`.
if [[ -d "$ROOT/scripts/shell" ]]; then
  cp -R "$ROOT/scripts/shell"/. "$STAGE/shell/"
  log "  bundled shell helpers ($(ls "$STAGE/shell" 2>/dev/null | wc -l | tr -d ' ') files)"
fi

# ─── 3.4.1. Bundle AppArmor profiles (ADR-0051) ──────────────────────────
# Profiles for catalog apps that need more than docker-default allows
# (powerlab-homeassistant: D-Bus to BlueZ for Bluetooth). install.sh
# loads them only when the host has AppArmor enabled.
if [[ -d "$ROOT/scripts/apparmor" ]]; then
  mkdir -p "$STAGE/apparmor"
  cp "$ROOT/scripts/apparmor"/powerlab-* "$STAGE/apparmor/"
  log "  bundled AppArmor profiles ($(ls "$STAGE/apparmor" | wc -l | tr -d ' ') files)"
fi

# ─── 3.5. Bundle community catalog (Umbrel-sync output) ──────────────────
# Pre-populated by .github/workflows/sync-umbrel-catalog.yml weekly. We
# ship whatever's in the repo's community-catalog/ dir into the tarball
# so a fresh install has the catalogue on first boot (no internet hop
# required for the community layer). If the dir is empty (e.g. before
# the first sync run), only .gitkeep is shipped — harmless.
if [[ -d "$ROOT/community-catalog" ]]; then
  cp -R "$ROOT/community-catalog"/. "$STAGE/community-catalog/"
  log "  bundled community-catalog ($(find "$STAGE/community-catalog" -name docker-compose.yml 2>/dev/null | wc -l | tr -d ' ') apps)"

  # Emit .curated-manifest listing the bundled app slugs (ADR-0039,
  # #450). The app-management boot-time migration reads this file to
  # remove any /var/lib/powerlab/community-catalog/Apps/<dir> that is
  # NOT in the bundled set — converging upgraded boxes (v0.6.x → v0.7.x)
  # back to the curated catalog without requiring a re-install. See
  # backend/app-management/pkg/config/curated_catalog_orphan_cleanup.go.
  manifest="$STAGE/community-catalog/.curated-manifest"
  {
    echo "# Generated by scripts/package-linux.sh — DO NOT edit by hand."
    echo "# One curated app slug per line. The app-management boot migration"
    echo "# (MigrateOrphanCuratedApps) removes Apps/<dir> entries not listed"
    echo "# here. Per ADR-0039 the bundled curated set is the sole source of"
    echo "# truth for the default catalog on a clean install."
    if [[ -d "$STAGE/community-catalog/Apps" ]]; then
      # Portable across GNU and BSD find — no -printf reliance.
      for d in "$STAGE/community-catalog/Apps"/*/; do
        [[ -d "$d" ]] && basename "$d"
      done | sort
    fi
  } > "$manifest"
  log "  emitted .curated-manifest ($(grep -cv '^#\|^$' "$manifest") apps)"
fi

# ─── 4. Sample config files ──────────────────────────────────────────────
log "Generating sample configs..."

cat > "$STAGE/conf/gateway.ini.sample" <<EOF
[common]
RuntimePath = /var/run/powerlab

[gateway]
# Default port. The installer will probe at install time and rewrite this
# to a free port (preferring 80, then 8765, then a probe up to 8775).
# 8765 is unassigned by IANA and not used by any common self-hosted tool,
# making it a safe fallback when 80 is already taken.
Port = 8765
EOF

cat > "$STAGE/conf/app-management.conf.sample" <<EOF
[common]
RuntimePath = /var/run/powerlab

[app]
LogPath = /var/log/powerlab
LogSaveName = app-management
LogFileExt = log
AppStorePath = /var/lib/powerlab/appstore
AppsPath = /var/lib/powerlab/apps
StoragePath = /DATA

[server]
# ADR-0038: only the local PowerLab community catalog is enabled by
# default. The CasaOS jsdelivr zip that was seeded here historically
# is stripped at startup by the legacy-store migration in
# pkg/config/init.go.
appstore = /var/lib/powerlab/community-catalog
EOF

cat > "$STAGE/conf/core.conf.sample" <<EOF
[common]
RuntimeRootPath = /var/run/powerlab/
LogPath = /var/log/powerlab/

[file]
DBPath = /var/lib/powerlab
ShellPath = /usr/share/powerlab/shell
UserDataPath = /var/lib/powerlab/conf
EOF

cat > "$STAGE/conf/user-service.conf.sample" <<EOF
[common]
RuntimePath = /var/run/powerlab

[user]
DBPath = /var/lib/powerlab
EOF

cat > "$STAGE/conf/message-bus.conf.sample" <<EOF
[common]
RuntimePath = /var/run/powerlab

[security]
# AllowedOrigins is a comma-separated list of full origins
# (scheme://host[:port]) permitted to open the SocketIO stream.
# Empty (default) -> only same-origin requests are accepted.
# See #219 + ADR-0023 for the full threat model.
#
# Example:
# AllowedOrigins=http://my-other-app.local:3000,http://192.168.1.20
AllowedOrigins=
EOF

cat > "$STAGE/conf/local-storage.conf.sample" <<EOF
[common]
RuntimePath = /var/run/powerlab
EOF

# powerlab-mcp's config loader (backend/powerlab-mcp/config/config.go)
# is forgiving — a missing file yields Default(), and unknown keys are
# ignored. The sample is documentation-grade: it shows operators what
# the three knobs are, all set to the values the binary already falls
# back to. Flat `Key = value` format (NOT INI), matching what the
# loader expects.
cat > "$STAGE/conf/mcp.conf.sample" <<EOF
# powerlab-mcp configuration (ADR-0034).
# Flat Key = value format. Unknown keys are ignored (forward-compatible
# across binary upgrades). A missing file is fine — the binary uses
# these defaults.

# Operator kill-switch. When 'true' the binary exits 0 BEFORE binding
# the listener — systemd records the start as successful and does NOT
# restart-loop. Flip to 'true' + 'systemctl restart powerlab-mcp' to
# stop the service surgically without 'systemctl mask' or editing the
# unit. Accepted truthy spellings: true | yes | on | 1 (case-insensitive).
Disabled = false

# Address the HTTP+MCP server binds to. ':9090' = all interfaces.
# The two-tier auth (loopback free, LAN requires user-service JWT)
# gates access, not the bind address.
ListenAddr = :9090

# Directory holding audit.jsonl (ADR-0035). The audit:// resources tail
# this file read-only. Must match where the gateway's audit middleware
# writes (default /var/log/powerlab/audit.jsonl, root:root 0600).
AuditDir = /var/log/powerlab

# PowerLab runtime directory where user-service publishes its address
# file. The read-tier JWT gate resolves the JWKS public key from there.
# Also used by coreproxy to read core's .url file (ADR-0044) and proxy
# system://utilization + other sysadmin resources.
RuntimePath = /var/run/powerlab

# Directory holding the bundled OpenAPI specs served by docs://api
# (ADR-0044). One file per PowerLab service named "<service>.yaml".
# Populated by install.sh at install time. A missing or empty
# directory makes docs://api return an empty manifest (no error).
OpenAPIDir = /usr/share/powerlab/openapi

# Directory journal://units scans for powerlab-<svc>.service units
# the agent can read via journal://{unit}. /etc/systemd/system is
# where install.sh drops the unit files. Override only if you've
# customised systemd's unit search path.
SystemdSystemDir = /etc/systemd/system

# Operator opt-in for destructive MCP tools (ADR-0046 batch 3) —
# install_app + uninstall_app. When false (the default) these tools
# are NOT registered: they don't appear in tools/list and an agent
# has no way to call them. Flipping to true means an authenticated
# agent can install or uninstall apps autonomously. install_app
# runs a deny-list compose validator first (no privileged: true,
# no Docker socket bind, no host namespace sharing, no dangerous
# cap_add, no raw devices, no sensitive host path binds) — but it
# IS still autonomous mutation. The panel-side "pending agent
# action" approval UI that would replace this gate is roadmap;
# until then the operator opts in here with documented threat-model
# acknowledgement.
EnableDestructiveTools = false

# Directory holding the PowerLab concept docs served by
# docs://concepts/{name} (ADR-0048). Also the source the
# compose_authoring MCP Prompt reads compose-conventions.md from.
# Populated by install.sh; a missing or empty dir yields an empty
# docs://concepts/index manifest (no error).
ConceptsDir = /usr/share/powerlab/docs/concepts

# Directory holding the PowerLab community catalog. Each app lives
# at <CatalogDir>/Apps/<id>/docker-compose.yml. catalog://app/{id}
# and catalog://index expose it; compose_authoring picks 3
# representative apps from here. install.sh lays down the bundled
# catalog at the path below.
CatalogDir = /var/lib/powerlab/community-catalog

# Operator opt-in for the sensitive sysadmin tier (ADR-0049) —
# journal://system/auth + journal://system/failures. When false
# (the default) these resources are NOT registered: they don't
# appear in resources/list and an agent has no URI to address.
#
# Flipping to true means an authenticated agent can read host
# auth journals — SSH attempts (usernames + source IPs of every
# probe), sudo invocations (who ran what privileged command,
# when), and login session events. That is legitimate enterprise
# observability ("did anyone try to log in last night?", "what
# privileged actions ran during the maintenance window?") and a
# real exposure if the JWT is compromised.
#
# Wire shape is locked: {ts, unit, hostname, message}. _PID,
# _CMDLINE, and _AUDIT_SESSION are deliberately omitted (argv
# routinely carries secrets — same name-only promise as
# system://processes). The MESSAGE field IS forwarded raw, so a
# `sudo command --password=hunter2` invocation that hits PAM's
# LOG_INFO path WILL surface that argument; documented limit.
#
# Single-switch-for-whole-tier semantics (mirrors
# EnableDestructiveTools). Restart powerlab-mcp after flipping
# to apply.
EnableSensitiveTier = false
EOF

# ─── 5. systemd units ────────────────────────────────────────────────────
log "Generating systemd unit files..."

for svc in "${SERVICES[@]}"; do
  # Each service that takes `-c` reads its config that way. The gateway is
  # special: it loads gateway.ini from constants.DefaultConfigPath itself
  # (no `-c` flag exists on its binary) and serves its UI embedded in the
  # binary (ADR-0043 — no `-w` flag in production). We emit the gateway
  # unit separately below.
  if [[ "$svc" == "gateway" ]]; then
    continue
  fi

  # Service ordering. The actual topology (verified by reading the
  # sources):
  #
  #   gateway      — STARTS FIRST. Writes /var/run/powerlab/management.url.
  #                  No PowerLab dependencies; only network + docker.
  #   message-bus  — Polls management.url for ~10s on startup; dies if
  #                  not found. Writes message-bus.url.
  #   user-service — Reads message-bus.url. Nil-deref-panics on startup
  #                  if absent (dials websocket before nil-check).
  #                  Writes user-service.url.
  #   app-management, local-storage — read message-bus.url.
  #   core         — reads message-bus.url + user-service.url.
  #
  # We use `Wants=` (soft) not `Requires=` (hard) because hard
  # `Requires=` makes one transient failure (e.g. message-bus
  # restarting) cascade to abort everyone. With `Wants=` + `After=` +
  # `ExecStartPre` waiting for the URL file, services can recover
  # individually. Type=simple gives no listen-readiness signal, so
  # ExecStartPre is the actual readiness gate.
  case "$svc" in
    message-bus)
      AFTER_LINE="After=network.target docker.service powerlab-gateway.service
Wants=powerlab-gateway.service"
      WAIT_LINES="ExecStartPre=/bin/bash -c 'for i in {1..30}; do [[ -f /var/run/powerlab/management.url ]] && exit 0; sleep 1; done; exit 1'"
      ;;
    user-service|local-storage|app-management)
      AFTER_LINE="After=network.target docker.service powerlab-gateway.service powerlab-message-bus.service
Wants=powerlab-gateway.service powerlab-message-bus.service"
      WAIT_LINES="ExecStartPre=/bin/bash -c 'for i in {1..30}; do [[ -f /var/run/powerlab/message-bus.url ]] && exit 0; sleep 1; done; exit 1'"
      ;;
    core)
      AFTER_LINE="After=network.target docker.service powerlab-gateway.service powerlab-message-bus.service powerlab-user-service.service
Wants=powerlab-gateway.service powerlab-message-bus.service powerlab-user-service.service"
      WAIT_LINES="ExecStartPre=/bin/bash -c 'for i in {1..30}; do [[ -f /var/run/powerlab/message-bus.url && -f /var/run/powerlab/user-service.url ]] && exit 0; sleep 1; done; exit 1'"
      ;;
    *)
      AFTER_LINE="After=network.target docker.service"
      WAIT_LINES=""
      ;;
  esac

  cat > "$STAGE/systemd/powerlab-$svc.service" <<EOF
[Unit]
Description=PowerLab $svc service
$AFTER_LINE
Wants=docker.service
# Looser StartLimit than systemd defaults (5 in 10s) to absorb
# upgrade-window flaps where dependent services are mid-restart
# and our ExecStartPre URL-file wait times out. 10 restarts in 60s
# tolerates ~6 minutes of cumulative thrash before systemd gives
# up — operator can recover via systemctl reset-failed + start per
# the lockout recovery doc. (#260 follow-up)
StartLimitBurst=10
StartLimitIntervalSec=60

[Service]
Type=simple
$WAIT_LINES
ExecStart=/usr/bin/powerlab-$svc -c /etc/powerlab/$svc.conf
Restart=always
RestartSec=5
PIDFile=/var/run/powerlab/$svc.pid
Environment=DOCKER_API_VERSION=1.44
Environment=HOME=/root

[Install]
WantedBy=multi-user.target
EOF
done

# Gateway: no flags. Config is loaded from constants.DefaultConfigPath
# (/gateway.ini) at startup, and the web UI is embedded in the binary
# (ADR-0043 phase 3 — no more `-w /usr/share/powerlab/www`). Gateway is
# the FIRST PowerLab service to come up — every backend reads
# management.url that gateway writes.
cat > "$STAGE/systemd/powerlab-gateway.service" <<EOF
[Unit]
Description=PowerLab gateway service
After=network.target docker.service
Wants=docker.service
# Looser StartLimit than systemd defaults. Gateway is the FIRST
# PowerLab service to come up + the LAST one operators can lose
# without losing UI access entirely — extra slack on its restart
# burst tolerance reduces lockout risk during upgrade flaps.
# (#260 follow-up — see docs/operations/lockout-recovery.md)
StartLimitBurst=10
StartLimitIntervalSec=60

[Service]
Type=simple
ExecStart=/usr/bin/powerlab-gateway
Restart=always
RestartSec=5
PIDFile=/var/run/powerlab/gateway.pid
Environment=DOCKER_API_VERSION=1.44
Environment=HOME=/root

[Install]
WantedBy=multi-user.target
EOF

# powerlab-mcp (ADR-0034, issue #599). Built outside the SERVICES loop
# because the unit shape differs from the standard service template:
#
#   · The binary takes `-conf <path>`, not `-c <path>` (the loop above
#     wires `-c`, which Go's flag package would reject with Exit(2),
#     looping forever under systemd).
#   · No URL-file ExecStartPre gate. /healthz + /version are loopback-
#     open and the read-tier JWT gate falls back cleanly when JWKS
#     isn't reachable yet — MCP is allowed to be the first thing up.
#     `After=` user-service is soft (Wants=) so LAN auth catches up
#     when user-service finishes its own boot.
#   · `User=root` because audit.jsonl is root:root 0600 (the gateway is
#     the only writer per ADR-0033). The .142 smoke confirmed any
#     non-root user fails audit:// reads with permission-denied; root
#     is the only choice that exposes the full observability surface.
#   · No DOCKER_API_VERSION env — MCP doesn't talk to Docker.
cat > "$STAGE/systemd/powerlab-mcp.service" <<EOF
[Unit]
Description=PowerLab MCP observability service
# Soft deps (Wants=, not Requires=) so MCP can boot when these are
# down — audit:// + journal:// of powerlab units don't need any of
# them. Core is included because ADR-0044's hybrid architecture
# proxies system://* to core (ADR-0044) + apps://* + docker://logs
# to app-management (ADR-0045). Without each soft dep the respective
# resource serves a structured <service>_unavailable payload and the
# agent pivots to the independent resources (audit + journal).
After=network.target powerlab-gateway.service powerlab-user-service.service powerlab-core.service powerlab-app-management.service
Wants=powerlab-gateway.service powerlab-user-service.service powerlab-core.service powerlab-app-management.service
# Looser StartLimit than systemd defaults, consistent with the rest of
# the stack. MCP is independent enough that flapping wouldn't lock the
# operator out of the UI, but matching the cohort simplifies
# operations.
StartLimitBurst=10
StartLimitIntervalSec=60

[Service]
Type=notify
User=root
ExecStart=/usr/bin/powerlab-mcp -conf /etc/powerlab/mcp.conf
Restart=always
RestartSec=5
# No PIDFile — Type=notify uses sd_notify(READY=1) for readiness, not a
# pidfile (the binary never writes one). No HOME=/root either: MCP
# doesn't exec a shell or hit Docker, so HOME has nothing to read.
# Other services keep HOME=/root because docker-cli + compose look at
# it; the MCP unit deliberately stays minimal.

[Install]
WantedBy=multi-user.target
EOF

# ─── 6. install.sh ───────────────────────────────────────────────────────
log "Generating install.sh..."
cat > "$STAGE/install.sh" <<'INSTALL_EOF'
#!/usr/bin/env bash
# PowerLab installer — run as root.
#
# Supports two modes:
#   default  — fresh install or in-place install. Idempotent.
#   --upgrade — same as default, plus:
#                · snapshot /etc/powerlab/, /var/lib/powerlab/db,
#                  /usr/bin/powerlab-*, and /etc/systemd/system/powerlab-*.service
#                  to /var/lib/powerlab/backups/pre-upgrade-<ts>/ BEFORE
#                  touching any of them
#                · run a 5-attempt health-check against the gateway after
#                  starting services; on failure, restore from the snapshot
#                  and start services again
#                · write /var/lib/powerlab/last-upgrade.json with
#                  {from, to, succeeded_at | failed_at, snapshot_path}
#                  so the UI can surface the result on next reload
#
# The `--upgrade` flag is set by `core` when it kicks off an in-UI
# update via POST /v1/powerlab-update/install. End users running
# install.sh manually never need to set it.
set -euo pipefail

# Sprint 14 #150 — capture install.sh stdout/stderr into a
# timestamped file under /var/log/powerlab so the operator can read
# back what happened during a previous (re)install via
# `powerlab-logs install`. Best-effort — if /var/log/powerlab can't
# be created (very rare), proceed without tee. Honour
# POWERLAB_NO_INSTALL_LOG=1 to skip this entirely (debug only).
if [[ "${POWERLAB_NO_INSTALL_LOG:-0}" != "1" ]] && mkdir -p /var/log/powerlab 2>/dev/null; then
  __POWERLAB_INSTALL_LOG="/var/log/powerlab/install-$(date -u +%Y%m%dT%H%M%SZ).log"
  exec > >(tee "$__POWERLAB_INSTALL_LOG") 2>&1
  # Rotate: keep the 10 newest install logs. Older files are
  # diagnostic-grade and not worth the disk on a small box.
  ls -t /var/log/powerlab/install-*.log 2>/dev/null | tail -n +11 | xargs -r rm -f
fi

UPGRADE_MODE=0
for arg in "$@"; do
  case "$arg" in
    --upgrade) UPGRADE_MODE=1 ;;
    "") ;;
    *) echo "Unknown argument: $arg (supported: --upgrade)" >&2; exit 1 ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "ERROR: install.sh must be run as root (sudo)." >&2
  exit 1
fi

# ── Refuse dev / test / CI bundles ──────────────────────────────────────
# Tarballs produced via `package-linux.sh <arch> 0.0.0-<tag>` carry the
# tag in VERSION_NEXT. Those are test artifacts (`0.0.0-ci`, `0.0.0-e2e`,
# `0.0.0-dev`); they MUST NOT install over a real PowerLab — the UI's
# "About" pane would display the dev stamp and the update-check would
# never offer a real release. Operators with a legitimate need (local
# integration testing) can override with POWERLAB_ALLOW_DEV_BUILD=1.
case "$VERSION_NEXT" in
  0.0.0-*)
    if [[ "${POWERLAB_ALLOW_DEV_BUILD:-0}" != "1" ]]; then
      cat >&2 <<EOF
ERROR: this tarball was built as a dev/test artifact (version "$VERSION_NEXT").
       Refusing to install — would leave the panel reporting a non-release
       version forever. Use a versioned tarball from a GitHub release, or
       set POWERLAB_ALLOW_DEV_BUILD=1 to force.
EOF
      exit 1
    fi
    echo "[powerlab-install] WARNING: installing dev/test bundle $VERSION_NEXT (POWERLAB_ALLOW_DEV_BUILD=1)" >&2
    ;;
esac

# ── Distro detection ────────────────────────────────────────────────────
# PowerLab is mostly distro-agnostic (Go binaries, systemd units, FHS
# paths). The only distro-specific surfaces are: error messages that
# suggest install/uninstall commands, and the "remove CasaOS first"
# instruction below. We detect ID from /etc/os-release and map to a
# package-manager hint string.
detect_distro_family() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck source=/dev/null
    . /etc/os-release
    case "${ID:-}${ID_LIKE:-}" in
      *debian*|*ubuntu*) echo "debian" ;;
      *fedora*|*rhel*|*centos*|*rocky*|*almalinux*|*amzn*) echo "rhel" ;;
      *suse*|*opensuse*) echo "suse" ;;
      *arch*|*manjaro*) echo "arch" ;;
      *) echo "unknown" ;;
    esac
  else
    echo "unknown"
  fi
}

DISTRO_FAMILY="$(detect_distro_family)"

docker_install_hint() {
  case "$DISTRO_FAMILY" in
    debian) echo "  apt-get update && apt-get install -y docker.io docker-compose-plugin" ;;
    rhel)   echo "  dnf install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin" ;;
    suse)   echo "  zypper install -y docker docker-compose" ;;
    arch)   echo "  pacman -Sy --noconfirm docker docker-compose" ;;
    *)      echo "  See https://docs.docker.com/engine/install/" ;;
  esac
}

casaos_uninstall_hint() {
  case "$DISTRO_FAMILY" in
    debian) echo "  apt remove --purge 'casaos*'" ;;
    rhel)   echo "  dnf remove 'casaos*'" ;;
    suse)   echo "  zypper remove 'casaos*'" ;;
    arch)   echo "  pacman -Rns \$(pacman -Qq | grep '^casaos')" ;;
    *)      echo "  (use your distro's package manager to remove casaos*)" ;;
  esac
}

if ! command -v docker &>/dev/null; then
  echo "ERROR: Docker is not installed. Install Docker Engine first." >&2
  echo "  Detected distro family: $DISTRO_FAMILY" >&2
  echo "$(docker_install_hint)" >&2
  echo "  Or see https://docs.docker.com/engine/install/" >&2
  exit 1
fi

# ── CasaOS coexistence notice ──────────────────────────────────────────
# PowerLab forked from CasaOS. Pre-ADR-0021 the two products shared
# Docker label namespace and AppData paths, which made coexistence
# fragile (each panel listed the other's containers; same-named apps
# fought over the same /DATA/AppData/<app>/ tree). After ADR-0021
# (issue #85) PowerLab uses io.powerlab.v1.* labels and a
# /DATA/PowerLabAppData/ tree of its own — they are independent.
#
# This block used to hard-block by default and require an opt-in flag
# to proceed. After ADR-0021 the technical reasons for blocking are
# gone, so it is now a friendly notice and proceeds unconditionally.
CASAOS_UNITS=$(systemctl list-unit-files --no-pager --no-legend 'casaos*.service' 2>/dev/null | awk '{print $1}' | grep -v '^$' || true)
if [[ -n "$CASAOS_UNITS" ]]; then
  echo ""
  echo "  ⓘ  Existing CasaOS installation detected — proceeding."
  echo ""
  echo "     Active CasaOS units:"
  while IFS= read -r u; do echo "       · $u"; done <<< "$CASAOS_UNITS"
  echo ""
  echo "     PowerLab and CasaOS coexist cleanly since ADR-0021 (#85):"
  echo "       · Different ports — CasaOS on :80, PowerLab on :8765"
  echo "       · Different Docker labels — io.powerlab.v1.* vs casaos"
  echo "       · Newly installed apps use /DATA/PowerLabAppData/"
  echo "         (apps already installed remain at /DATA/AppData/ —"
  echo "          see ADR-0021 'existing-app migration deferred')"
  echo ""
  echo "     Each panel only sees its own apps. Browse http://<this-host>:8765"
  echo "     for PowerLab; http://<this-host>/ continues to serve CasaOS."
  echo ""
fi

HERE="$(cd "$(dirname "$0")" && pwd)"

# ── Upgrade snapshot ────────────────────────────────────────────────────
SNAPSHOT_DIR=""
PREVIOUS_VERSION=""
if (( UPGRADE_MODE )); then
  TS=$(date -u +%Y%m%dT%H%M%SZ)
  PREVIOUS_VERSION=$(awk -F'=' '/^[[:space:]]*VERSION[[:space:]]*=/ {gsub(/[[:space:]"]/,"",$2); print $2; exit}' /etc/powerlab/version 2>/dev/null || echo "unknown")
  SNAPSHOT_DIR="/var/lib/powerlab/backups/pre-upgrade-${TS}"
  echo "[powerlab-install] Upgrade mode — taking snapshot to $SNAPSHOT_DIR"
  mkdir -p "$SNAPSHOT_DIR"/{etc,bin,systemd,db,share}
  # Configs (small, always)
  if [[ -d /etc/powerlab ]]; then cp -a /etc/powerlab/. "$SNAPSHOT_DIR/etc/" 2>/dev/null || true; fi
  # Binaries (5-6 files, ~100MB total)
  cp /usr/bin/powerlab-* "$SNAPSHOT_DIR/bin/" 2>/dev/null || true
  # Systemd units
  cp /etc/systemd/system/powerlab-*.service "$SNAPSHOT_DIR/systemd/" 2>/dev/null || true
  # User DB (tiny — just o_users table + key/value)
  if [[ -f /var/lib/powerlab/db ]]; then cp -a /var/lib/powerlab/db "$SNAPSHOT_DIR/db/" 2>/dev/null || true; fi
  # Static UI (the only large item — symlinks instead of copying when
  # disk is tight; copies are safer though)
  if [[ -d /usr/share/powerlab/www ]]; then cp -a /usr/share/powerlab/www "$SNAPSHOT_DIR/share/" 2>/dev/null || true; fi
  echo "[powerlab-install]   snapshot: $(du -sh "$SNAPSHOT_DIR" | awk '{print $1}')"

  # Retention: keep the last N snapshots, prune older ones. Without
  # this, every upgrade leaves behind ~100MB of binaries + UI bundle
  # in /var/lib/powerlab/backups/ → disk fills up over time. A
  # single user reported 4 snapshots accumulated in one debugging
  # session — the v0.5.4 prod incident retrospective surfaced this.
  #
  # `ls -1t` sorts by mtime descending, head/tail let us keep the
  # newest N. POWERLAB_BACKUP_KEEP env var lets ops override (set
  # to a higher number for paranoid retention; set to 0 to keep
  # ALL — useful for forensic post-mortems). Default keeps just
  # enough for a 2-step rollback (current upgrade's snapshot +
  # the previous one).
  KEEP="${POWERLAB_BACKUP_KEEP:-3}"
  if [[ "$KEEP" =~ ^[0-9]+$ ]] && (( KEEP > 0 )); then
    pruned=0
    while IFS= read -r old_snap; do
      rm -rf "$old_snap"
      pruned=$((pruned + 1))
    done < <(ls -1dt /var/lib/powerlab/backups/pre-upgrade-* 2>/dev/null | tail -n +$((KEEP + 1)))
    if (( pruned > 0 )); then
      echo "[powerlab-install]   pruned $pruned old snapshot(s) (keeping $KEEP newest)"
    fi
  fi
fi

echo "[powerlab-install] Creating directories..."
install -d -m 0755 /etc/powerlab
# /var/lib/powerlab/db is critical: message-bus's persistent SQLite db
# lives at /var/lib/powerlab/db/message-bus.db. message-bus's repository
# code only mkdir's the *runtime* db path, not the persist db path, so
# without this dir it panics on first start with "out of memory (14)"
# (sqlite's confusing rendering of SQLITE_CANTOPEN).
install -d -m 0755 /var/lib/powerlab/{apps,appstore,conf,backups,db,community-catalog}
install -d -m 0755 /var/log/powerlab
install -d -m 0755 /var/run/powerlab
install -d -m 0755 /usr/share/powerlab
install -d -m 0755 /usr/share/powerlab/shell
install -d -m 0755 /usr/share/powerlab/openapi
install -d -m 0755 /usr/share/powerlab/docs/concepts
install -d -m 0755 /DATA/AppData
install -d -m 0755 /mnt/powerlab

echo "[powerlab-install] Installing binaries to /usr/bin..."
install -m 0755 "$HERE/bin/powerlab-"* /usr/bin/

# ADR-0043 phase 3: the UI is embedded in the gateway binary. Remove any
# stale on-disk bundle from a prior www-model install so the upgraded
# gateway serves its embedded copy (the old systemd unit's `-w` flag is
# also gone after the unit is reinstalled + reloaded below). Without this
# the gateway would keep serving the previous release's UI from disk.
echo "[powerlab-install] Removing legacy on-disk UI (now embedded, ADR-0043)..."
rm -rf /usr/share/powerlab/www

# Install shell helpers under /usr/share/powerlab/shell. Currently:
#   - local-storage-helper.sh — USB/SD auto-mount lifecycle (#464,
#     audit doc docs/audits/usb-sd-automount-gap-2026-05-17.md)
# Sourced by backend/local-storage/service/{usb,disk}.go via
# `source $ShellPath/local-storage-helper.sh; FUNC args`.
if [[ -d "$HERE/shell" ]]; then
  echo "[powerlab-install] Installing shell helpers to /usr/share/powerlab/shell..."
  install -m 0755 "$HERE/shell/"*.sh /usr/share/powerlab/shell/ 2>/dev/null || true
fi

# Install and load AppArmor profiles for catalog apps (ADR-0051).
# Only when the kernel has AppArmor enabled and apparmor_parser exists;
# elsewhere app-management simply doesn't apply them. Best-effort: a
# profile that fails to load leaves the app on Docker's default.
if [[ -d "$HERE/apparmor" ]]; then
  if [[ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)" == "Y" ]] && command -v apparmor_parser >/dev/null 2>&1; then
    echo "[powerlab-install] Installing AppArmor profiles to /etc/apparmor.d..."
    for profile in "$HERE/apparmor/"powerlab-*; do
      [[ -f "$profile" ]] || continue
      dest="/etc/apparmor.d/$(basename "$profile")"
      install -m 0644 "$profile" "$dest"
      if ! apparmor_parser -r -W "$dest"; then
        echo "[powerlab-install] WARN: could not load AppArmor profile $(basename "$profile"); apps that use it fall back to Docker's default profile" >&2
      fi
    done
  else
    echo "[powerlab-install] AppArmor not enabled on this host; skipping PowerLab AppArmor profiles."
  fi
fi

# Install OpenAPI specs under /usr/share/powerlab/openapi/. ADR-0044:
# powerlab-mcp's docs:// resource family serves these to the agent so
# it can self-discover the PowerLab API surface — same specs the
# Scalar docs portal exposes (ADR-0008), MCP-shaped. mcp.conf points
# at OpenAPIDir; default is this path. World-readable (0644) so a
# non-root operator can curl / less the specs for debugging.
if [[ -d "$HERE/openapi" ]]; then
  echo "[powerlab-install] Installing OpenAPI specs to /usr/share/powerlab/openapi..."
  install -m 0644 "$HERE/openapi/"*.yaml /usr/share/powerlab/openapi/ 2>/dev/null || true
fi

# Install concept docs under /usr/share/powerlab/docs/concepts/. ADR-0048:
# powerlab-mcp's docs://concepts/{name} exposes them as MCP resources, and
# the compose_authoring MCP Prompt sources compose-conventions.md from
# here. World-readable so a non-root operator can read them directly.
if [[ -d "$HERE/docs/concepts" ]]; then
  echo "[powerlab-install] Installing concept docs to /usr/share/powerlab/docs/concepts..."
  install -m 0644 "$HERE/docs/concepts/"*.md /usr/share/powerlab/docs/concepts/ 2>/dev/null || true
fi

# Docker container log rotation — without this, a chatty app container
# can fill the host disk with unbounded json-file logs (Docker's default
# driver has no rotation). Patches /etc/docker/daemon.json to set
# max-size=10m, max-file=3 per container (~30 MB rolling per app).
# Idempotent: existing operator values are preserved; skips if jq missing.
echo "[powerlab-install] Configuring Docker container log rotation..."
if command -v jq &>/dev/null; then
  DAEMON_JSON=/etc/docker/daemon.json
  mkdir -p /etc/docker
  if [[ ! -f "$DAEMON_JSON" ]]; then
    echo '{}' > "$DAEMON_JSON"
  fi
  jq '
    if has("log-driver") then . else .["log-driver"] = "json-file" end
    | if has("log-opts") then . else .["log-opts"] = {"max-size": "10m", "max-file": "3"} end
  ' "$DAEMON_JSON" > "$DAEMON_JSON.new" && mv "$DAEMON_JSON.new" "$DAEMON_JSON"
  if systemctl is-active docker &>/dev/null; then
    systemctl reload docker 2>/dev/null || systemctl kill -s SIGHUP docker 2>/dev/null || true
  fi
  echo "[powerlab-install]   Docker log rotation set to max-size=10m, max-file=3."
else
  echo "[powerlab-install]   Skipped (jq not installed). Apt: apt install jq; then re-run."
fi

# Install/refresh community catalog at /var/lib/powerlab/community-catalog.
# ADR-0039 requires the tarball's curated set be the sole source of truth
# on default install — operator catalog additions live as DISTINCT source
# entries (registered via Settings → Catalog, stored under separate
# appstore workdirs), not by editing this directory in place.
#
# Wipe-then-copy semantics (issue #450): on upgrade from a release that
# shipped a larger curated set, the old Apps/ entries would otherwise
# remain on disk and continue to surface in the store. Removing Apps/
# first and replacing it with the bundled tree guarantees the install
# state matches the release contents byte-for-byte. The wider
# community-catalog/ dir is preserved (README, .gitkeep, x-powerlab-*.md
# etc.) — only the Apps/ subtree is replaced.
#
# The catalog is bundled from the powerlab-store repo at release time
# (scripts/bundle-store.sh); there is no install-time or post-install
# upstream sync. Operators who want a different catalog register a custom
# source via Settings → Catalog.
if [[ -d "$HERE/community-catalog" ]]; then
  echo "[powerlab-install] Installing community catalog..."
  rm -rf /var/lib/powerlab/community-catalog/Apps
  cp -R "$HERE/community-catalog"/. /var/lib/powerlab/community-catalog/
fi

# Install the PAM service policy at /etc/pam.d/powerlab. PowerLab's
# Linux auth path (auth_os_pam_linux.go) prefers this service over the
# more-restrictive `login` policy, which on many distros pulls in
# pam_nologin / pam_securetty / MOTD modules that block valid web-panel
# logins. The policy below is intentionally minimal — pam_unix.so only,
# meaning auth flows straight to /etc/shadow with whatever hash
# algorithm the host uses (yescrypt, SHA-512, …) and account validity
# checks (locked, expired) are honoured. Admins who want to layer
# additional modules (pam_tally2, pam_faillock, pam_2fa, …) can edit
# this file in place — install.sh refuses to overwrite an existing one.
if [[ ! -f /etc/pam.d/powerlab ]]; then
  echo "[powerlab-install] Installing PAM policy at /etc/pam.d/powerlab..."
  cat > /etc/pam.d/powerlab <<'PAM_EOF'
#%PAM-1.0
# PowerLab web-panel authentication policy.
# Edit to add 2FA, faillock, etc.; install.sh leaves an existing file
# untouched on upgrades.
auth     required   pam_unix.so
account  required   pam_unix.so
PAM_EOF
  chmod 0644 /etc/pam.d/powerlab
fi

# Snapshot whether gateway.ini ALREADY existed before this install — used
# to decide whether the user has explicit config we must preserve, or if
# this is a fresh install where we may probe for a free port. Captured
# *before* the sample-copy step below.
GATEWAY_INI_PREEXISTED=no
[[ -f /etc/powerlab/gateway.ini ]] && GATEWAY_INI_PREEXISTED=yes

echo "[powerlab-install] Installing sample configs to /etc/powerlab/ (only if not present)..."
for sample in "$HERE/conf/"*.sample; do
  base="$(basename "${sample%.sample}")"
  if [[ ! -f "/etc/powerlab/$base" ]]; then
    install -m 0644 "$sample" "/etc/powerlab/$base"
  fi
done

# Stop any running PowerLab services BEFORE probing for free ports.
# Without this step the port probe sees our own previous gateway holding
# the configured port and incorrectly classifies it as "busy", causing
# upgrades to silently move the gateway to a different port. Stopping
# first guarantees the probe sees the real state of the host.
# mcp is appended (issue #599) — last in start order, included here so
# install.sh stops it cleanly before swapping the binary.
SERVICES=(gateway message-bus user-service core app-management local-storage mcp)
for svc in "${SERVICES[@]}"; do
  systemctl stop "powerlab-$svc.service" 2>/dev/null || true
done

# ── Migrate /var/lib/casaos/* → /var/lib/powerlab/* (issue #158) ─────────
# v0.5.4 flipped service paths from /var/lib/casaos to /var/lib/powerlab
# (per PR #140), but install.sh did not migrate existing data. Result on
# a v0.5.x → v0.5.4 upgrade: user-service started fresh against an empty
# /var/lib/powerlab/db/, no users, login returns 400, UI completely
# unusable. Hot-fixed on the affected host by manually copying the DBs.
#
# Logic is in scripts/migrate-casaos-data.sh and tested by
# scripts/migrate-casaos-data_test.sh — kept in a standalone file so
# the regression test can exercise it directly with PREFIX override.
if [[ -f "$HERE/migrate-casaos-data.sh" ]]; then
  # shellcheck disable=SC1091
  source "$HERE/migrate-casaos-data.sh"
  migrate_casaos_data
fi

# ── L5 split-brain audit — warn if any service has 2 DB copies ─────────
# The boot-time check in each service main.go (paths.AssertNoSplitBrain)
# will refuse to start. This audit fires earlier so the operator sees
# the problem during install.sh output rather than discovering it via
# a service that won't start. Same checks, friendlier surface.
# See docs/audits/db-paths.md for the full layered strategy.
audit_split_brain() {
  local entry svc a b
  local issues=0
  # Pairs to check: <svc>|<path-a>|<path-b>. If both are non-empty
  # files, the service will refuse to start. core has THREE candidate
  # paths (in-use, casaos-conf-preserve, future-canonical) so emits
  # multiple pair entries.
  for entry in \
      "user-service|/var/lib/powerlab/user.db|/var/lib/powerlab/db/user.db" \
      "local-storage|/var/lib/powerlab/local-storage.db|/var/lib/powerlab/db/local-storage.db" \
      "core|/var/lib/powerlab/db/casaOS.db|/var/lib/casaos/db/casaOS.db" \
      "core|/var/lib/powerlab/db/casaOS.db|/var/lib/powerlab/core.db" \
      "core|/var/lib/casaos/db/casaOS.db|/var/lib/powerlab/core.db" \
      "message-bus|/var/lib/powerlab/db/message-bus.db|/var/lib/powerlab/message-bus.db"; do
    svc="${entry%%|*}"
    a="${entry#*|}"; a="${a%%|*}"
    b="${entry##*|}"
    if [[ -s "$a" ]] && [[ -s "$b" ]]; then
      echo "[powerlab-install] WARN: $svc has split-brain — both" >&2
      echo "[powerlab-install]   $a" >&2
      echo "[powerlab-install]   $b" >&2
      echo "[powerlab-install]   exist with data. The service will refuse to start." >&2
      echo "[powerlab-install]   Pick the authoritative copy (likely the most-recent), then" >&2
      echo "[powerlab-install]   move the other to <file>.bak.\$(date +%s) before starting." >&2
      issues=$((issues + 1))
    fi
  done
  if [[ "$issues" == "0" ]]; then
    echo "[powerlab-install] split-brain audit: OK"
  fi
}
audit_split_brain

# ── Pick the gateway port and write it into gateway.ini ─────────────────
# Decision matrix:
#   · Pre-existing gateway.ini → trust it. The user (or a previous
#     install) already chose a port; never silently overwrite their
#     decision on upgrade. The "stop services first" step above means
#     we are not fooled by an outdated probe result.
#   · Fresh install → probe in this order: 8765 (IANA-unassigned, the
#     PowerLab default — and crucially a non-standard port, which
#     bypasses Chrome's HTTPS-First Mode that fires on :80), then
#     8766..8775, then 80 as last-resort fallback.
echo "[powerlab-install] Selecting gateway port..."
port_in_use() {
  ss -tlnH 2>/dev/null | awk '{print $4}' | sed -E 's|.*:([0-9]+)$|\1|' | grep -qx "$1"
}

CURRENT_PORT="$(awk -F'=' '/^[[:space:]]*Port[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2; exit}' /etc/powerlab/gateway.ini 2>/dev/null || true)"
CHOSEN_PORT=""

if [[ "$GATEWAY_INI_PREEXISTED" == "yes" ]] && [[ "$CURRENT_PORT" =~ ^[0-9]+$ ]]; then
  # Existing install: respect the configured port unconditionally.
  CHOSEN_PORT="$CURRENT_PORT"
  echo "[powerlab-install]   → keeping configured port $CHOSEN_PORT"
else
  # Fresh install: probe.
  for p in 8765 8766 8767 8768 8769 8770 8771 8772 8773 8774 8775 80; do
    if ! port_in_use "$p"; then CHOSEN_PORT="$p"; break; fi
  done
  if [[ -z "$CHOSEN_PORT" ]]; then
    echo "ERROR: could not find a free port for the PowerLab gateway." >&2
    exit 1
  fi
  echo "[powerlab-install]   → fresh install, using port $CHOSEN_PORT"
  # Rewrite the Port = line in the freshly-copied gateway.ini.
  sed -i.bak -E "s/^[[:space:]]*Port[[:space:]]*=.*/Port = $CHOSEN_PORT/" /etc/powerlab/gateway.ini
  rm -f /etc/powerlab/gateway.ini.bak
fi

echo "[powerlab-install] Installing systemd units..."
install -m 0644 "$HERE/systemd/"*.service /etc/systemd/system/

# Self-heal: older PowerLab releases (≤ v0.1.1) shipped a gateway unit
# with a bogus `-c /etc/powerlab/gateway.conf` flag the binary doesn't
# accept, leaving the service stuck in restart-loop. Strip it on every
# install so existing hosts auto-recover when they upgrade.
sed -i 's| -c /etc/powerlab/gateway.conf||g' /etc/systemd/system/powerlab-gateway.service

systemctl daemon-reload

echo "[powerlab-install] Enabling and starting services..."
# mcp is appended last (issue #599). powerlab-mcp.service sets
# After=powerlab-gateway.service powerlab-user-service.service so
# systemd handles real ordering — the array order here only controls
# the systemctl enable/restart loop, not actual startup sequencing.
SERVICES=(gateway message-bus user-service core app-management local-storage mcp)
for svc in "${SERVICES[@]}"; do
  systemctl enable "powerlab-$svc.service" >/dev/null
  systemctl reset-failed "powerlab-$svc.service" 2>/dev/null || true
  systemctl restart "powerlab-$svc.service"
done

# Wait briefly for gateway to come up + verify it's actually listening on
# the port we just chose.
sleep 2
GATEWAY_UP=no
for _ in 1 2 3 4 5; do
  if curl -fsS -m 1 "http://127.0.0.1:${CHOSEN_PORT}/" >/dev/null 2>&1; then
    GATEWAY_UP=yes
    break
  fi
  sleep 1
done

# Persist the version this install put down so future runs know what
# to roll back FROM. Done unconditionally (fresh install + upgrade)
# so an upgrade can always read PREVIOUS_VERSION cleanly. The
# VERSION_NEXT bash variable was sed-injected by package-linux.sh
# right after the heredoc.
if [[ "$GATEWAY_UP" == "yes" ]]; then
  echo "VERSION = \"${VERSION_NEXT:-unknown}\"" > /etc/powerlab/version
fi

# ── Upgrade rollback (only when --upgrade was passed) ──────────────────
if (( UPGRADE_MODE )); then
  if [[ "$GATEWAY_UP" == "yes" ]]; then
    NEW_VERSION="${VERSION_NEXT:-unknown}"
    echo "[powerlab-install]   upgrade succeeded — gateway responding on $CHOSEN_PORT"
    cat > /var/lib/powerlab/last-upgrade.json <<JSON
{
  "from": "${PREVIOUS_VERSION}",
  "to": "${NEW_VERSION}",
  "result": "success",
  "succeeded_at": "$(date -u +%FT%TZ)",
  "snapshot_path": "${SNAPSHOT_DIR}"
}
JSON
  else
    echo "[powerlab-install]   upgrade FAILED — gateway not responding. Rolling back from snapshot."
    # Stop everything before swapping back so the kernel does not
    # hold open file handles to the broken binaries.
    for svc in gateway message-bus user-service core app-management local-storage mcp; do
      systemctl stop "powerlab-$svc.service" 2>/dev/null || true
    done
    # Restore from snapshot. We deliberately do NOT touch
    # /var/lib/powerlab/{apps,appstore} — those are user data and
    # were never modified by the upgrade either.
    cp -a "$SNAPSHOT_DIR"/etc/. /etc/powerlab/ 2>/dev/null || true
    cp -a "$SNAPSHOT_DIR"/bin/. /usr/bin/ 2>/dev/null || true
    cp -a "$SNAPSHOT_DIR"/systemd/. /etc/systemd/system/ 2>/dev/null || true
    if [[ -f "$SNAPSHOT_DIR/db/db" ]]; then cp -a "$SNAPSHOT_DIR/db/db" /var/lib/powerlab/db; fi
    if [[ -d "$SNAPSHOT_DIR/share/www" ]]; then rm -rf /usr/share/powerlab/www && cp -a "$SNAPSHOT_DIR/share/www" /usr/share/powerlab/www; fi
    systemctl daemon-reload
    for svc in gateway message-bus user-service core app-management local-storage mcp; do
      systemctl reset-failed "powerlab-$svc.service" 2>/dev/null || true
      systemctl start "powerlab-$svc.service"
    done
    sleep 4
    cat > /var/lib/powerlab/last-upgrade.json <<JSON
{
  "from": "${PREVIOUS_VERSION}",
  "to": "unknown",
  "result": "rolled_back",
  "failed_at": "$(date -u +%FT%TZ)",
  "snapshot_path": "${SNAPSHOT_DIR}",
  "diagnostic": "Gateway did not respond on http://127.0.0.1:${CHOSEN_PORT}/ within 7 seconds after the binary swap. Snapshot restored. Check journalctl -u powerlab-gateway for the underlying failure."
}
JSON
    echo "[powerlab-install]   rolled back to previous version. last-upgrade.json written."
    exit 1
  fi
fi

# Detect the primary LAN IP (first non-loopback IPv4 address). `hostname -I`
# is Linux-specific and returns space-separated IPs.
LAN_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
HOSTNAME_SHORT="$(hostname -s 2>/dev/null || hostname)"

GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[0;33m'
DIM='\033[2m'
RESET='\033[0m'

echo ""
if [[ "$GATEWAY_UP" == "yes" ]]; then
  printf "${GREEN}┌─────────────────────────────────────────────────────────────┐${RESET}\n"
  printf "${GREEN}│${RESET}  ${GREEN}✓ PowerLab is installed and running${RESET}                       ${GREEN}│${RESET}\n"
  printf "${GREEN}└─────────────────────────────────────────────────────────────┘${RESET}\n"
else
  printf "  PowerLab is installed but the gateway is not responding yet.\n"
  printf "  Check the logs: journalctl -u powerlab-gateway -f\n"
fi

# Browser URLs include the chosen port unless it's 80 (where the browser
# implicitly assumes :80 and we'd just be adding noise).
PORT_SUFFIX=""
if [[ "$CHOSEN_PORT" != "80" ]]; then
  PORT_SUFFIX=":$CHOSEN_PORT"
fi

echo ""
if [[ -n "$CASAOS_UNITS" ]]; then
  printf "  ${YELLOW}⚠  CasaOS is also installed on this host.${RESET}\n"
  printf "     PowerLab is at port ${PORT_SUFFIX#:} (URLs below).\n"
  printf "     Your existing CasaOS continues at http://<this-host>/ (port 80).\n"
  printf "     ${DIM}Apps you install in PowerLab will NOT appear in CasaOS, and vice versa.${RESET}\n"
  echo ""
fi
echo "  Open PowerLab in your browser:"
echo ""
printf "    ${CYAN}→  http://localhost${PORT_SUFFIX}${RESET}                ${DIM}(on this machine)${RESET}\n"
if [[ -n "$LAN_IP" ]]; then
  printf "    ${CYAN}→  http://${LAN_IP}${PORT_SUFFIX}${RESET}      ${DIM}(any device on this LAN)${RESET}\n"
fi
# mDNS hostname: avahi only publishes the system's own hostname.
# `powerlab.local` only resolves if the host's static hostname is
# literally `powerlab`. We print the host's actual hostname here, not
# the misleading `powerlab.local` (which used to suggest mDNS aliasing
# we don't actually have — see issue #33).
if [[ -n "$HOSTNAME_SHORT" ]]; then
  printf "    ${CYAN}→  http://${HOSTNAME_SHORT}.local${PORT_SUFFIX}${RESET}      ${DIM}(via Bonjour/mDNS — requires nss-mdns on Linux clients)${RESET}\n"
  if [[ "$HOSTNAME_SHORT" != "powerlab" ]]; then
    printf "    ${DIM}                                            (To use http://powerlab.local, run: sudo hostnamectl set-hostname powerlab && sudo systemctl restart avahi-daemon powerlab-gateway)${RESET}\n"
  fi
fi
echo ""
echo "  First sign-in: use your operating-system username and password."
echo ""
printf "  ${DIM}Service status: systemctl status powerlab-gateway${RESET}\n"
printf "  ${DIM}Logs:           journalctl -u powerlab-gateway -f${RESET}\n"
printf "  ${DIM}Uninstall:      sudo /usr/share/powerlab/uninstall.sh${RESET}\n"
echo ""
INSTALL_EOF
# Inject the version this release advertises so the rollback path can
# write `VERSION = "X.Y.Z"` to /etc/powerlab/version on success and
# stamp the last-upgrade.json record. The placeholder is at the top
# of the file (right after `set -euo pipefail`) so the awk in the
# rollback block finds it without recursing through the body.
sed -i.bak "1a\\
VERSION_NEXT=\"$VERSION\"
" "$STAGE/install.sh"
rm -f "$STAGE/install.sh.bak"
chmod +x "$STAGE/install.sh"

# Ship the standalone CasaOS-data migration script alongside install.sh
# (issue #158). install.sh sources it via `$HERE/migrate-casaos-data.sh`.
# The script is also unit-tested directly via
# scripts/migrate-casaos-data_test.sh — keeping it standalone keeps the
# test surface small.
cp "$ROOT/scripts/migrate-casaos-data.sh" "$STAGE/migrate-casaos-data.sh"
chmod +x "$STAGE/migrate-casaos-data.sh"

# ─── 7. uninstall.sh ─────────────────────────────────────────────────────
cat > "$STAGE/uninstall.sh" <<'UNINSTALL_EOF'
#!/usr/bin/env bash
# PowerLab uninstaller — run as root. Does NOT delete /DATA/AppData by default.
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "ERROR: uninstall.sh must be run as root." >&2
  exit 1
fi

SERVICES=(gateway message-bus user-service core app-management local-storage mcp)

echo "[powerlab-uninstall] Stopping services..."
for svc in "${SERVICES[@]}"; do
  systemctl disable --now "powerlab-$svc.service" 2>/dev/null || true
  rm -f "/etc/systemd/system/powerlab-$svc.service"
done
systemctl daemon-reload

echo "[powerlab-uninstall] Removing PowerLab AppArmor profiles..."
for profile in /etc/apparmor.d/powerlab-*; do
  [[ -f "$profile" ]] || continue
  apparmor_parser -R "$profile" 2>/dev/null || true
  rm -f "$profile"
done

echo "[powerlab-uninstall] Removing binaries and static UI..."
rm -f /usr/bin/powerlab-*
rm -rf /usr/share/powerlab

echo "[powerlab-uninstall] Done. Configs in /etc/powerlab and data in /DATA/AppData kept."
echo "  Remove manually if desired:  rm -rf /etc/powerlab /var/lib/powerlab /var/log/powerlab /var/run/powerlab"
UNINSTALL_EOF
chmod +x "$STAGE/uninstall.sh"

# ─── 8. README ───────────────────────────────────────────────────────────
cat > "$STAGE/README.md" <<EOF
# PowerLab v$VERSION (linux-$ARCH)

## Install

\`\`\`bash
sudo ./install.sh
\`\`\`

Requires Docker Engine ≥ 20.10. The installer creates \`/etc/powerlab\`,
\`/var/lib/powerlab\`, \`/var/log/powerlab\`, \`/var/run/powerlab\`, and
\`/DATA/AppData\` (for app data volumes).

After install: open **http://powerlab.local** from any device on your LAN
(via Bonjour/mDNS). Or **http://localhost** on the host itself.

## Uninstall

\`\`\`bash
sudo ./uninstall.sh
\`\`\`

App data in \`/DATA/AppData\` is preserved by default.

## Layout

| Path | Contents |
|---|---|
| /usr/bin/powerlab-* | Service binaries (gateway embeds the static UI — ADR-0043) |
| /etc/powerlab/*.conf | Configuration |
| /var/lib/powerlab | App store cache, app YAMLs |
| /var/log/powerlab | Service logs |
| /var/run/powerlab | PID files, runtime URLs |
| /DATA/AppData | Bind-mount root for installed apps |
EOF

# ─── 9. Tarball ──────────────────────────────────────────────────────────
log "Creating tarball..."
cd "$OUT"
tar -czf "$TARBALL" "$(basename "$STAGE")"

# Also publish under a stable, version-less filename so the
# `releases/latest/download/powerlab-linux-<arch>.tar.gz` URL in the README
# keeps working across releases. Both tarballs are identical bytes — the
# stable name is just a copy.
STABLE_TARBALL="$OUT/powerlab-linux-$ARCH.tar.gz"
cp "$TARBALL" "$STABLE_TARBALL"

# ─── 10. Release manifest ───────────────────────────────────────────────
# Emit `manifest.json` describing this release. The host-side updater
# (issue #21, see docs/UPDATE_MANIFEST.md) fetches this file to decide
# whether to offer the upgrade. We write two copies:
#   · $OUT/manifest.json — uploaded as a release asset so the updater
#     can fetch ~2 KB of metadata before pulling the 60 MB tarball
#   · $STAGE/manifest.json — re-tarred into the bundle so install.sh
#     inside the tarball has the same view of what it shipped
#
# The build-manifest tool needs both arch tarballs to compute the
# per-arch SHA-256 + size. We invoke it with whichever tarball this
# script just produced; if the OTHER arch's tarball is sitting in
# $OUT from a previous run, include it too.
log "Generating manifest.json..."
MANIFEST_ARGS=(-version "$VERSION" -repo neochaotic/powerlab)
if [[ -f "$OUT/powerlab-${VERSION}-linux-amd64.tar.gz" ]]; then
  MANIFEST_ARGS+=(-amd64-tarball "$OUT/powerlab-${VERSION}-linux-amd64.tar.gz")
fi
if [[ -f "$OUT/powerlab-${VERSION}-linux-arm64.tar.gz" ]]; then
  MANIFEST_ARGS+=(-arm64-tarball "$OUT/powerlab-${VERSION}-linux-arm64.tar.gz")
fi
(cd "$ROOT" && go run ./scripts/build-manifest "${MANIFEST_ARGS[@]}") > "$OUT/manifest.json"
cp "$OUT/manifest.json" "$STAGE/manifest.json"

# Re-tar the bundle so the new manifest.json is included. We could
# instead tar.append, but rebuilding from scratch is simpler and the
# extra second of tar work is invisible compared to the npm build.
tar -czf "$TARBALL" "$(basename "$STAGE")"
cp "$TARBALL" "$STABLE_TARBALL"

SIZE=$(du -sh "$TARBALL" | awk '{print $1}')
log "Done."
log ""
log "  $TARBALL ($SIZE)"
log "  $STABLE_TARBALL (stable URL)"
log "  $OUT/manifest.json (release manifest — uploaded as separate asset)"
log ""
log "Deploy: copy to a Linux host, extract, and run sudo ./install.sh"
