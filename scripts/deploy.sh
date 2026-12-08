#!/usr/bin/env bash
# Package an app directory and deploy it to Embarko.
#
# Usage:
#   ./deploy.sh [path-to-app-dir] [app-name] [version]
#
# All args are optional:
#   - app-dir defaults to the current directory
#   - app-name defaults to the "name" field in package.json, or the folder name,
#     slugified to 3-63 lowercase letters, digits and dashes with no dash at
#     either end (a name passed explicitly must already follow that rule)
#     — no project needs to exist beforehand, the first deploy of a new
#     name auto-creates it; the name is unique platform-wide though (it's
#     also the live subdomain), so a name already taken by another company
#     fails with code "app_name_taken" — see https://embarko.ai/docs/errors
#   - version defaults to the current git short SHA if in a git repo, else a timestamp
#
# Always pass a unique version — never reuse a floating tag such as "latest".
#
# Changing an app someone else (or an earlier session) deployed? Get its live
# code first, so your deploy does not take their changes off the live app:
#   ./deploy.sh pull <app-name> [dir]      (unpacks into ./<app-name>-live by default)
# Every deploy records which live version the folder was made from in
# ".embarko-base" (commit it with the app, like "appId" in embarko.json), and
# Embarko refuses a deploy built on an older version than what is live
# (code "live_has_newer_code"). https://embarko.ai/docs/source.md
#
# Optional environment variables:
#   DEPLOY_TOKEN   — your company deploy token. If unset, this deploys
#                    ANONYMOUSLY: a live but temporary app (auto-deleted
#                    after 24h unless kept via the claim link it prints —
#                    see https://embarko.ai/docs/claim for how to get one,
#                    including by email with no dashboard visit at all).
#   EMBARKO_WORKSPACE_ID
#                  — which workspace a NEW app goes to, when the Embarko key
#                    is a personal one and the person is in several. Sent as
#                    the `X-Company-Id` header. Without it, Embarko answers
#                    code "workspace_required" and lists the workspaces: ask
#                    the person, set this, run again. Ignored for an app that
#                    already exists (a redeploy follows the app).
#   EMBARKO_APP_TYPE
#                  — the app's category (`X-App-Type`). Optional, one of:
#                    AI Tool, Personal, Business, Productivity, Education,
#                    Game, Developer Tool, Other.
#   EMBARKO_APP_SUMMARY
#                  — what the app does and who it is for (`X-App-Summary`):
#                    one or two plain sentences, max 300 chars. Optional, but
#                    send it whenever you can.
#   EMBARKO_DEPLOY_NOTE
#                  — what THIS deploy changes and why, one plain sentence, max
#                    500 chars (`X-Deploy-Note`). Shown to whoever picks the app
#                    up next (GET /apps/<app>/context). Optional, but send it
#                    on every deploy. Never put a secret or key in it.
#   EMBARKO_AGENT_NAME
#                  — which agent is deploying, e.g. "claude-code", "claude",
#                    "chatgpt", "cursor". Sent as the `X-Agent-Name` header
#                    so the app's deploy history shows who deployed it.
#                    Optional; falls back to "claude-code" when run inside
#                    Claude Code, and is omitted otherwise.
#   EMBARKO_PREVIEW
#                  — deploy as a PREVIEW of the app instead of to the live
#                    app: a second copy at <app-name>--<preview>.embarko.app,
#                    beside live, that someone with "Can edit" puts live.
#                    Lowercase letters, digits and single dashes, up to 20
#                    (name it after the change, e.g. "new-look"). The same
#                    name again updates that preview. Needs the Embarko key.
#                    Sent as the `X-Preview` header.
#                    See https://embarko.ai/docs/previews.md
#   EMBARKO_PREVIEW_NOTE
#                  — with EMBARKO_PREVIEW: what this change is, in one or two
#                    plain sentences for the person who will look at it (what
#                    they will notice, anything they must set up). Shown on the
#                    preview and in the review email; up to 400 characters.
#                    Sent percent-encoded as the `X-Preview-Note` header. Left
#                    out, the preview keeps the note from its last deploy.
#   EMBARKO_OVERWRITE_LIVE
#                  — set to 1 ONLY when the person said to replace the live
#                    version with this code although it is newer than the
#                    code this folder was made from (the deploy was refused
#                    with "live_has_newer_code"). It takes the newer
#                    version's changes off the live app (they are kept and
#                    can be put back from the app's versions list) and the
#                    people it affects are emailed. Sent as `X-Overwrite-Live`.
#   EMBARKO_LP_VARIANT
#                  — landing-page attribution only: which marketing page
#                    produced this deploy. Sent as the `lp_variant` header,
#                    which the deploy prompt on embarko.ai used to carry
#                    inline back when that prompt was raw curl. Purely
#                    informational — never required, and absent for every
#                    deploy that didn't start from a landing page.

set -euo pipefail

if [[ "${1:-}" =~ ^(-h|--help)$ ]]; then
  echo "Usage: ./deploy.sh [path-to-app-dir] [app-name] [version]"
  echo "       ./deploy.sh pull <app-name> [dir]"
  echo ""
  echo "Package an app directory and deploy it to Embarko."
  echo "  path-to-app-dir  Defaults to current directory"
  echo "  app-name         Defaults to package.json name or folder name"
  echo "  version          Defaults to git short SHA or timestamp"
  echo ""
  echo "pull: download the code that is live now into a new folder (default"
  echo "./<app-name>-live), so a change is made on top of it."
  exit 0
fi

# Reads one field from a JSON reply; prints nothing if it is absent.
json_field() {
  node -e '
    let v = JSON.parse(require("fs").readFileSync(0));
    for (const k of process.argv[1].split(".")) v = v == null ? undefined : v[k];
    if (v !== undefined && v !== null) console.log(v);
  ' "$1" 2>/dev/null || true
}

# pull: the live code of an app, unpacked into a new folder, with
# ".embarko-base" saying which live version it is. A change made there and
# deployed from there is checked against what is live. Secrets are not in it
# (.env files are left out): Embarko keeps them as the app's env vars.
if [[ "${1:-}" == "pull" ]]; then
  PULL_APP="${2:-}"
  if [[ -z "$PULL_APP" ]]; then
    echo "Usage: ./deploy.sh pull <app-name> [dir]" >&2
    exit 1
  fi
  PULL_DIR="${3:-./${PULL_APP}-live}"
  # The key: DEPLOY_TOKEN, else the file an earlier run saved (as a deploy does below).
  EMBARKO_CREDENTIALS="${EMBARKO_CREDENTIALS_FILE:-$HOME/.embarko/credentials}"
  if [[ -z "${DEPLOY_TOKEN:-}" && -r "$EMBARKO_CREDENTIALS" ]]; then
    DEPLOY_TOKEN=$(grep -v '^[[:space:]]*#' "$EMBARKO_CREDENTIALS" | tr -d '[:space:]' | head -1)
  fi
  if [[ -z "${DEPLOY_TOKEN:-}" ]]; then
    echo "ERROR: pulling an app's code needs the Embarko key. Set DEPLOY_TOKEN, or save it to ${EMBARKO_CREDENTIALS}." >&2
    exit 1
  fi
  if [[ -e "$PULL_DIR" ]] && [[ -n "$(ls -A "$PULL_DIR" 2>/dev/null)" ]]; then
    echo "ERROR: ${PULL_DIR} already has files in it. Pull into a new folder, then bring your changes across:" >&2
    echo "    ./deploy.sh pull ${PULL_APP} ./${PULL_APP}-live-new" >&2
    exit 1
  fi
  PULL_REPLY=$(curl -sS -H "Authorization: Bearer ${DEPLOY_TOKEN}" "https://ship.embarko.ai/api/apps/${PULL_APP}/source" || true)
  PULL_URL=$(echo "$PULL_REPLY" | json_field url)
  if [[ -z "$PULL_URL" ]]; then
    echo "==> Could not get the code of ${PULL_APP}:" >&2
    echo "$PULL_REPLY" >&2
    PULL_NEXT=$(echo "$PULL_REPLY" | json_field next)
    [[ -n "$PULL_NEXT" ]] && echo "==> Next: ${PULL_NEXT}" >&2
    exit 1
  fi
  PULL_ID=$(echo "$PULL_REPLY" | json_field deploymentId)
  PULL_VERSION=$(echo "$PULL_REPLY" | json_field version)
  PULL_TMP=$(mktemp "${TMPDIR:-/tmp}/embarko-pull.XXXXXX")
  mkdir -p "$PULL_DIR"
  if ! curl -sSL -o "$PULL_TMP" "$PULL_URL" || ! tar -xzf "$PULL_TMP" -C "$PULL_DIR"; then
    rm -f "$PULL_TMP"
    echo "==> The download failed. Run the same command again (the link works for 10 minutes)." >&2
    exit 1
  fi
  rm -f "$PULL_TMP"
  [[ -n "$PULL_ID" ]] && printf '%s\n' "$PULL_ID" > "$PULL_DIR/.embarko-base"
  echo "==> The live code of ${PULL_APP} (${PULL_VERSION:-live}) is in ${PULL_DIR}."
  echo "==> Next: make your change in ${PULL_DIR} (if you already changed another copy, bring those changes across), then deploy from it: ./deploy.sh ${PULL_DIR} ${PULL_APP}"
  echo "    .env files are not included. Embarko keeps the app's variables; add your own locally only if you run it here."
  exit 0
fi

APP_DIR="${1:-.}"
DEPLOY_URL="https://ship.embarko.ai/apps"

# Fail-fast connectivity probe, BEFORE packaging anything. A network-
# sandboxed agent environment (a fixed outbound-domain allowlist — common
# for browser/cloud-based AI coding tools, e.g. Claude's cloud sandbox)
# fails at the CONNECTION level here, distinct from a real HTTP response
# (even a 404/405 from this GET means the network path itself is fine —
# this endpoint only accepts POST, so a non-2xx status is expected and
# irrelevant; only a curl-level connection failure matters). Checking
# this deterministically, before any packaging/upload work, means every
# agent gives the same precise remedy instead of guessing after a
# confusing failure mid-deploy.
if ! curl -sS --connect-timeout 5 -o /dev/null "$DEPLOY_URL" 2>/tmp/embarko-probe-error; then
  echo "==> ERROR: cannot reach ship.embarko.ai at all (connection/DNS failure, not an HTTP error)." >&2
  echo "    This is almost always a network-sandboxed agent environment with a fixed" >&2
  echo "    outbound-domain allowlist, not a real Embarko problem." >&2
  echo "" >&2
  echo "    Fix — pick one:" >&2
  echo "    1. If you can change your agent platform's network settings, allow these" >&2
  echo "       three domains: embarko.ai, ship.embarko.ai, *.embarko.app" >&2
  echo "       (In Claude specifically: Organization settings -> Capabilities ->" >&2
  echo "       domain allowlist -> add them, or switch to \"All domains\". This is an" >&2
  echo "       org-admin setting, and it only applies to NEW conversations/sessions —" >&2
  echo "       start a fresh one after changing it.)" >&2
  echo "    2. If you can't change that setting yourself, tell the person running you" >&2
  echo "       exactly the above — the three domains and that exact settings path —" >&2
  echo "       instead of reporting a generic deploy failure." >&2
  echo "    3. Or ask them to run this exact script from an environment with normal" >&2
  echo "       network access instead (their own machine, or any agent that isn't" >&2
  echo "       sandboxed) — nothing else needs to change." >&2
  rm -f /tmp/embarko-probe-error
  exit 1
fi
rm -f /tmp/embarko-probe-error

# The app name is the live subdomain, so it has to be a DNS label — the
# same rule hostnsoft-api enforces: 3-63 lowercase letters, digits and
# dashes, not starting or ending with a dash, and no "xn--" prefix.

# Turn free text (a package name, a folder name) into that shape. `tr -cs`
# squeezes every run of other characters, the trailing newline included,
# into one dash — it behaves the same in GNU and BSD tr, unlike sed's `\+`,
# which macOS's sed treats as a literal plus.
slugify_app_name() {
  local name
  name=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-')
  name=${name#-}
  name=${name:0:63}
  name=${name%-}
  printf '%s' "$name"
}

# Print what's wrong with a name, or nothing if the API will accept it.
app_name_problem() {
  local name=$1
  if [[ -z "$name" ]]; then
    echo "it is empty"
  elif [[ ! "$name" =~ ^[a-z0-9-]+$ ]]; then
    echo "it may only contain lowercase letters, digits and dashes"
  elif (( ${#name} < 3 )); then
    echo "it must be at least 3 characters"
  elif (( ${#name} > 63 )); then
    echo "it must be at most 63 characters"
  elif [[ "$name" == -* || "$name" == *- ]]; then
    echo "it can't start or end with a dash"
  elif [[ "$name" == xn--* ]]; then
    echo "it can't start with xn--"
  fi
}

# Infer app name if not passed explicitly. A name passed in is checked as
# is, never rewritten — silently deploying under a different name than the
# one asked for would be worse than failing.
if [[ -n "${2:-}" ]]; then
  APP_NAME="$2"
  APP_NAME_SOURCE="the app-name argument"
else
  RAW_NAME=""
  if [[ -f "$APP_DIR/package.json" ]]; then
    # The path goes in as an argument, not spliced into the JS: a quote in
    # it would break the code, and Git Bash only converts paths it can see.
    RAW_NAME=$(node -p "require(require('path').resolve(process.argv[1])).name || ''" "$APP_DIR/package.json" 2>/dev/null || true)
    APP_NAME_SOURCE="package.json"
  fi
  if [[ -z "$RAW_NAME" ]]; then
    RAW_NAME=$(basename "$(cd -- "$APP_DIR" && pwd)")
    APP_NAME_SOURCE="the folder name"
  fi
  APP_NAME=$(slugify_app_name "$RAW_NAME")
fi

APP_NAME_PROBLEM=$(app_name_problem "$APP_NAME")
if [[ -n "$APP_NAME_PROBLEM" ]]; then
  echo "ERROR: app name '$APP_NAME' (from $APP_NAME_SOURCE) won't be accepted: $APP_NAME_PROBLEM." >&2
  echo "App names are 3-63 lowercase letters, digits and dashes, and can't start or end with a dash." >&2
  echo "Pass one explicitly: ./deploy.sh <app-dir> <app-name> [version]" >&2
  exit 1
fi

# Infer version if not passed explicitly
if [[ -n "${3:-}" ]]; then
  VERSION="$3"
elif git -C "$APP_DIR" rev-parse --short HEAD >/dev/null 2>&1; then
  VERSION=$(git -C "$APP_DIR" rev-parse --short HEAD)
else
  VERSION=$(date +%Y%m%d-%H%M%S)
fi

TARBALL="/tmp/${APP_NAME}.tar.gz"

# Fail fast locally if the app uses window.storage — Embarko's deploy
# API rejects this at build time anyway, but catching it here saves a
# packaging + upload round trip.
if grep -rlF --include='*.js' --include='*.jsx' --include='*.ts' --include='*.tsx' \
    --exclude-dir=node_modules --exclude-dir=.git --exclude-dir=dist --exclude-dir=build \
    -- 'window.storage' "$APP_DIR" >/tmp/embarko-storage-check 2>/dev/null; then
  echo "ERROR: found window.storage usage (not supported on Embarko) in:" >&2
  cat /tmp/embarko-storage-check >&2
  echo "Use SQLite (better-sqlite3) instead, writing under DATA_DIR." >&2
  echo "Details: https://embarko.ai/docs/data" >&2
  rm -f /tmp/embarko-storage-check
  exit 1
fi
rm -f /tmp/embarko-storage-check

# Fail fast on a "wrapper root": a package.json that declares no
# dependencies of its own and delegates the build to a subdirectory (the
# usual frontend/backend repo layout). Embarko installs dependencies at
# the root of what you upload and nowhere else, so the subdirectory's
# node_modules is never created and the delegated build dies on a missing
# command (exit 127) minutes into the build. The deploy API rejects this
# too (code "app_nested_in_subdirectory") — this check just saves the
# packaging + upload round trip. Mirrors detectDelegatingRoot in the
# server's detect-manifest-root.js; keep the two in step.
if [[ -f "$APP_DIR/package.json" ]]; then
  EMBARKO_DELEGATES_TO=$(node -e '
    const fs = require("fs"), path = require("path");
    const dir = process.argv[1];
    let pkg;
    try { pkg = JSON.parse(fs.readFileSync(path.join(dir, "package.json"), "utf8")); } catch { process.exit(0); }
    if (Object.keys(pkg.dependencies || {}).length + Object.keys(pkg.devDependencies || {}).length > 0) process.exit(0);
    const patterns = [/--prefix[= ]+(\S+)/, /--cwd[= ]+(\S+)/, /--dir[= ]+(\S+)/, /(?:^|&&|;|\|)\s*cd\s+([^\s&;|]+)/];
    const candidates = [];
    for (const name of ["build", "start"]) {
      const text = (pkg.scripts || {})[name];
      if (typeof text !== "string") continue;
      for (const p of patterns) { const m = p.exec(text); if (m) candidates.push(m[1]); }
    }
    const ws = Array.isArray(pkg.workspaces) ? pkg.workspaces
      : (pkg.workspaces && Array.isArray(pkg.workspaces.packages) ? pkg.workspaces.packages : []);
    for (const w of ws) if (typeof w === "string") candidates.push(w);
    for (let c of candidates) {
      c = c.replace(/^\.\//, "").replace(/\/+$/, "");
      if (!c || c === "." || c.includes("..") || path.isAbsolute(c)) continue;
      if (fs.existsSync(path.join(dir, c, "package.json"))) { console.log(c); break; }
    }
  ' "$APP_DIR" 2>/dev/null || true)

  if [[ -n "$EMBARKO_DELEGATES_TO" ]]; then
    echo "ERROR: ${APP_DIR}/package.json has no dependencies of its own and hands its build" >&2
    echo "    to '${EMBARKO_DELEGATES_TO}/'. Embarko installs dependencies only at the root of" >&2
    echo "    what you upload, so ${EMBARKO_DELEGATES_TO}/node_modules would never be created and" >&2
    echo "    the build would fail on a missing command (exit code 127)." >&2
    echo "" >&2
    echo "    Fix — deploy the app itself, not the folder above it:" >&2
    echo "      ./scripts/deploy.sh ${APP_DIR%/}/${EMBARKO_DELEGATES_TO}" >&2
    echo "" >&2
    echo "    Note: one deploy = one app. If this repo also has a separate backend," >&2
    echo "    deploy it separately under its own app name." >&2
    exit 1
  fi
fi

# Fail fast on a static site with no entry point. Build detection needs an
# index.html at the archive root; a folder holding only landing.html (or a
# single generated page under some other name) builds into nothing servable
# and fails several minutes later, at the build step, with a message that
# doesn't name the real cause. Only applies when there is no other buildable
# manifest — a Node/Python/Go app is detected by its manifest, not by HTML.
EMBARKO_MANIFESTS=(package.json requirements.txt pyproject.toml go.mod Gemfile composer.json Cargo.toml)
EMBARKO_HAS_MANIFEST=0
for _m in "${EMBARKO_MANIFESTS[@]}"; do
  if [[ -e "$APP_DIR/$_m" ]]; then EMBARKO_HAS_MANIFEST=1; break; fi
done

# Fail fast if the app's manifest (or index.html) is nested one level down
# instead of at $APP_DIR's root — e.g. an archive that unpacked with an
# extra wrapping folder ("myapp/myapp/..."). Embarko's build only looks at
# $APP_DIR's own root; a nested manifest packages into nothing buildable
# there and fails several minutes later, deep inside the build step, with
# a cryptic error (e.g. "npm run build ... exit code: 127") that doesn't
# name the real cause. Only checked when the root has neither a manifest
# nor an index.html — if the root already has something buildable, there's
# nothing to detect here.
if (( EMBARKO_HAS_MANIFEST == 0 )) && [[ ! -e "$APP_DIR/index.html" ]]; then
  EMBARKO_NESTED_HIT=""
  for _d in "$APP_DIR"/*/; do
    [[ -d "$_d" ]] || continue
    case "$(basename "$_d")" in node_modules|.git|.next|dist|venv|__pycache__) continue ;; esac
    for _m in "${EMBARKO_MANIFESTS[@]}" index.html; do
      if [[ -e "${_d}${_m}" ]]; then EMBARKO_NESTED_HIT="${_d}${_m}"; break 2; fi
    done
  done
  if [[ -n "$EMBARKO_NESTED_HIT" ]]; then
    EMBARKO_NESTED_DIR=$(dirname "$EMBARKO_NESTED_HIT")
    echo "ERROR: no app manifest (package.json, requirements.txt, ...) or index.html found" >&2
    echo "    at the root of ${APP_DIR}, but found one in: ${EMBARKO_NESTED_HIT}" >&2
    echo "" >&2
    echo "    Your app files look nested one level too deep — likely an extra wrapping" >&2
    echo "    folder from how this was extracted or downloaded." >&2
    echo "" >&2
    echo "    Fix — point this script at the actual app folder instead:" >&2
    echo "      ./scripts/deploy.sh ${EMBARKO_NESTED_DIR}" >&2
    echo "    (or move everything from inside ${EMBARKO_NESTED_DIR}/ up into ${APP_DIR}/ and rerun)" >&2
    exit 1
  fi
fi
# nullglob so a directory with no .html at all yields an empty array rather
# than the literal pattern; restored immediately, the rest of the script does
# not expect it.
shopt -q nullglob && _EMBARKO_NULLGLOB_WAS_SET=1 || _EMBARKO_NULLGLOB_WAS_SET=0
shopt -s nullglob
EMBARKO_ROOT_HTML=("$APP_DIR"/*.html)
(( _EMBARKO_NULLGLOB_WAS_SET )) || shopt -u nullglob

if [[ ! -e "$APP_DIR/index.html" ]] \
   && (( EMBARKO_HAS_MANIFEST == 0 )) \
   && (( ${#EMBARKO_ROOT_HTML[@]} > 0 )); then
  echo "ERROR: this looks like a static site with no index.html at its root." >&2
  echo "Found instead:" >&2
  printf '  %s\n' "${EMBARKO_ROOT_HTML[@]}" >&2
  echo "Embarko's build detection serves index.html — rename or copy the page" >&2
  echo "to ${APP_DIR}/index.html and run this again." >&2
  exit 1
fi

echo "==> App: ${APP_NAME}  Version: ${VERSION}"
echo "==> Packaging ${APP_DIR} -> ${TARBALL}"
# What to leave out of the upload.
#
# .env* is never sent: whatever is in the tarball ends up in the deployed
# image, so a packaged .env puts its secrets there. Set them as env vars
# instead. Matches at any depth, like the public docs' tar.
#
# A script cannot look inside folders the way an agent can, so the rest is a
# fixed list of names that are never source in any language Railpack builds.
# Folder names that are sometimes source ("build", "lib", "deps") are
# deliberately left in; a bigger upload beats a broken build. dist is handled
# separately below.
EMBARKO_TAR_EXCLUDES=(
  --exclude='.git'
  --exclude='.env*'
  --exclude='.embarko-base'
  --exclude='.DS_Store'
  --exclude='node_modules' --exclude='.next' --exclude='.nuxt' --exclude='.svelte-kit'
  --exclude='.cache' --exclude='.parcel-cache' --exclude='.turbo'
  --exclude='venv' --exclude='.venv' --exclude='__pycache__' --exclude='.pytest_cache'
  --exclude='.mypy_cache' --exclude='.ruff_cache' --exclude='*.pyc'
  --exclude='vendor' --exclude='.bundle'
  --exclude='target' --exclude='_build' --exclude='.elixir_ls'
)

# A Python virtual environment can have any name, but it always holds a
# pyvenv.cfg marker file, so those folders are found and excluded by marker.
VENV_EXCLUDES=()
while IFS= read -r cfg; do
  rel=${cfg#"$APP_DIR"/}; rel=${rel%/pyvenv.cfg}
  [[ -n "$rel" && "$rel" != "pyvenv.cfg" ]] && VENV_EXCLUDES+=("--exclude=./$rel")
done < <(find "$APP_DIR" -mindepth 2 -maxdepth 4 -name pyvenv.cfg -not -path '*/node_modules/*' 2>/dev/null)
(( ${#VENV_EXCLUDES[@]} > 0 )) && echo "==> Leaving out virtual environment(s): ${VENV_EXCLUDES[*]#--exclude=./}"
(( ${#VENV_EXCLUDES[@]} > 0 )) && EMBARKO_TAR_EXCLUDES+=("${VENV_EXCLUDES[@]}")

# dist is dropped only at the root, and only when package.json has a build
# script, i.e. when the platform will regenerate it. Anywhere else it is
# real content: a prebuilt static site's assets (public/dist/app.js), a
# Staticfile's "root: dist", a committed server bundle. That rules out an
# --exclude pattern: a bare 'dist' matches at every depth, and bsdtar (the
# tar on macOS) also ignores a "./dist" anchor. So the top-level entries
# are named here instead, with the root dist left off the list.
EMBARKO_DROP_ROOT_DIST=0
if [[ -f "$APP_DIR/package.json" ]] && node -e '
    const pkg = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    process.exit(typeof (pkg.scripts || {}).build === "string" ? 0 : 1);
  ' "$APP_DIR/package.json" 2>/dev/null; then
  EMBARKO_DROP_ROOT_DIST=1
fi
shopt -q dotglob && _EMBARKO_DOTGLOB_WAS_SET=1 || _EMBARKO_DOTGLOB_WAS_SET=0
shopt -q nullglob && _EMBARKO_NULLGLOB_WAS_SET=1 || _EMBARKO_NULLGLOB_WAS_SET=0
shopt -s dotglob nullglob
EMBARKO_TAR_ENTRIES=()
for _e in "$APP_DIR"/*; do
  _e=$(basename "$_e")
  if [[ "$_e" == dist ]] && (( EMBARKO_DROP_ROOT_DIST )); then continue; fi
  EMBARKO_TAR_ENTRIES+=("./$_e")   # "./" keeps member paths as they were
done
(( _EMBARKO_DOTGLOB_WAS_SET )) || shopt -u dotglob
(( _EMBARKO_NULLGLOB_WAS_SET )) || shopt -u nullglob
(( ${#EMBARKO_TAR_ENTRIES[@]} > 0 )) || EMBARKO_TAR_ENTRIES=(.)

tar -czf "$TARBALL" "${EMBARKO_TAR_EXCLUDES[@]}" -C "$APP_DIR" "${EMBARKO_TAR_ENTRIES[@]}"

# Built as an array, not a string — an empty DEPLOY_TOKEN must OMIT the
# Authorization header entirely (anonymous deploy), not send an empty
# Bearer value, which the API would reject as an invalid token (401)
# rather than treating it as anonymous.
# A token in the environment wins; otherwise fall back to the credential
# file an earlier run saved. Without this fallback the skill's "store it
# and stop asking" instruction would be a lie — the value would sit on
# disk and every later deploy would still go out anonymously.
EMBARKO_CREDENTIALS="${EMBARKO_CREDENTIALS_FILE:-$HOME/.embarko/credentials}"
if [[ -z "${DEPLOY_TOKEN:-}" && -r "$EMBARKO_CREDENTIALS" ]]; then
  # First non-empty, non-comment line, whitespace and quotes stripped, and a
  # leading "DEPLOY_TOKEN=" / "export DEPLOY_TOKEN=" dropped: agents save the
  # file in all of those shapes (2026-12-06: one did, and the next agent on
  # the same machine sent the whole line as the key and got a 401).
  DEPLOY_TOKEN=$(grep -v '^[[:space:]]*#' "$EMBARKO_CREDENTIALS" | grep -m1 . | tr -d '[:space:]"'"'" | sed -E 's/^(export)?DEPLOY_TOKEN=//')
  [[ -n "$DEPLOY_TOKEN" ]] && echo "==> Using the saved Embarko key in ${EMBARKO_CREDENTIALS}."
fi

# Header values are ASCII: anything else (and spaces, quotes, newlines) is
# sent percent-encoded, which hostnsoft-deploy decodes.
percent_encode() {
  local hex byte out=""
  for hex in $(printf '%s' "$1" | od -An -v -tx1); do
    byte=$((16#$hex))
    if (( (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || byte == 45 || byte == 46 || byte == 95 || byte == 126 )); then
      out+=$(printf "\\x$hex")
    else
      out+="%$(printf '%s' "$hex" | tr 'a-f' 'A-F')"
    fi
  done
  printf '%s' "$out"
}

# A preview: checked here so a bad name or a missing key stops before any
# upload. https://embarko.ai/docs/previews.md
CURL_PREVIEW_ARGS=()
if [[ -n "${EMBARKO_PREVIEW:-}" ]]; then
  if [[ ! "$EMBARKO_PREVIEW" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ || ${#EMBARKO_PREVIEW} -gt 20 ]]; then
    echo "ERROR: EMBARKO_PREVIEW=\"${EMBARKO_PREVIEW}\" is not a preview name: use lowercase letters, digits and single dashes, up to 20 (e.g. new-look)." >&2
    exit 1
  fi
  if [[ -z "${DEPLOY_TOKEN:-}" ]]; then
    echo "ERROR: a preview needs the Embarko key. Set DEPLOY_TOKEN, or save it to ${EMBARKO_CREDENTIALS}." >&2
    exit 1
  fi
  CURL_PREVIEW_ARGS=(-H "X-Preview: ${EMBARKO_PREVIEW}")
  if [[ -n "${EMBARKO_PREVIEW_NOTE:-}" ]]; then
    CURL_PREVIEW_ARGS+=(-H "X-Preview-Note: $(percent_encode "${EMBARKO_PREVIEW_NOTE:0:400}")")
  else
    echo "==> No EMBARKO_PREVIEW_NOTE: the preview keeps its last note. Say what you changed, in one or two plain sentences, so the person looking at it knows."
  fi
  echo "==> Deploying a preview \"${EMBARKO_PREVIEW}\" of ${APP_NAME}. The live app does not change."
fi

# The stale-deploy guard (https://embarko.ai/docs/source.md): the live
# version this folder was made from, saved by the last deploy or pull in
# ".embarko-base". Sent so Embarko can refuse a deploy that would take a
# newer version's changes off the live app. A missing, unreadable or
# conflicted file is simply not sent; a preview has its own starting point.
CURL_GUARD_ARGS=()
EMBARKO_BASE=""
if [[ -z "${EMBARKO_PREVIEW:-}" && -r "$APP_DIR/.embarko-base" ]]; then
  EMBARKO_BASE=$(head -1 "$APP_DIR/.embarko-base" | tr -d '[:space:]')
  if [[ "$EMBARKO_BASE" =~ ^[A-Za-z0-9_-]{1,64}$ ]]; then
    CURL_GUARD_ARGS=(-H "X-Base-Deployment: ${EMBARKO_BASE}")
  else
    EMBARKO_BASE=""
  fi
fi
if [[ "${EMBARKO_OVERWRITE_LIVE:-}" == "1" && -z "${EMBARKO_PREVIEW:-}" ]]; then
  CURL_GUARD_ARGS+=(-H "X-Overwrite-Live: true")
  echo "==> EMBARKO_OVERWRITE_LIVE=1: replacing the live version even if it is newer than this code."
fi

CURL_AUTH_ARGS=()
if [[ -n "${DEPLOY_TOKEN:-}" ]]; then
  CURL_AUTH_ARGS=(-H "Authorization: Bearer ${DEPLOY_TOKEN}")
else
  echo "==> No Embarko key (DEPLOY_TOKEN) set — deploying anonymously: a live but TEMPORARY app,"
  echo "    deleted after 24h unless kept. The reply carries a claim link for that."
fi

# Landing-page attribution, if this deploy came from one. Same array
# treatment as the auth header above, for the same reason: an unset
# variable must omit the header entirely rather than send an empty one.
CURL_ATTRIBUTION_ARGS=()
if [[ -n "${EMBARKO_LP_VARIANT:-}" ]]; then
  CURL_ATTRIBUTION_ARGS=(-H "lp_variant: ${EMBARKO_LP_VARIANT}")
fi

# Which workspace a new app goes to — same array treatment again.
CURL_WORKSPACE_ARGS=()
if [[ -n "${EMBARKO_WORKSPACE_ID:-}" ]]; then
  CURL_WORKSPACE_ARGS=(-H "X-Company-Id: ${EMBARKO_WORKSPACE_ID}")
fi

# What the app is for, if known — same array treatment again.
CURL_APP_TYPE_ARGS=()
if [[ -n "${EMBARKO_APP_TYPE:-}" ]]; then
  CURL_APP_TYPE_ARGS=(-H "X-App-Type: ${EMBARKO_APP_TYPE}")
fi
# What the app does. Line breaks become spaces: a header is one line.
if [[ -n "${EMBARKO_APP_SUMMARY:-}" ]]; then
  CURL_APP_TYPE_ARGS+=(-H "X-App-Summary: ${EMBARKO_APP_SUMMARY//[$'\r\n']/ }")
fi
# What this deploy changes and why. Same one-line treatment, cut to 500.
if [[ -n "${EMBARKO_DEPLOY_NOTE:-}" ]]; then
  EMBARKO_DEPLOY_NOTE="${EMBARKO_DEPLOY_NOTE//[$'\r\n']/ }"
  CURL_APP_TYPE_ARGS+=(-H "X-Deploy-Note: ${EMBARKO_DEPLOY_NOTE:0:500}")
fi

# Which agent is deploying — same array treatment. Claude Code marks its
# own shells with CLAUDECODE=1, so that one needs no instruction to set.
EMBARKO_AGENT_NAME="${EMBARKO_AGENT_NAME:-}"
if [[ -z "$EMBARKO_AGENT_NAME" && "${CLAUDECODE:-}" == "1" ]]; then
  EMBARKO_AGENT_NAME="claude-code"
fi
CURL_AGENT_ARGS=()
if [[ -n "$EMBARKO_AGENT_NAME" ]]; then
  CURL_AGENT_ARGS=(-H "X-Agent-Name: ${EMBARKO_AGENT_NAME}")
fi

echo "==> Deploying to ${DEPLOY_URL}"
# Each array is expanded as ${A[@]+"${A[@]}"} rather than "${A[@]}": with
# `set -u`, the bash 3.2 that ships with macOS treats an EMPTY array as
# unbound and exits, which is every anonymous deploy (no auth header) and
# most others (no landing-page, app-type or agent-name header).
RESPONSE=$(curl -sS -X POST "$DEPLOY_URL" \
  ${CURL_AUTH_ARGS[@]+"${CURL_AUTH_ARGS[@]}"} \
  ${CURL_ATTRIBUTION_ARGS[@]+"${CURL_ATTRIBUTION_ARGS[@]}"} \
  ${CURL_WORKSPACE_ARGS[@]+"${CURL_WORKSPACE_ARGS[@]}"} \
  ${CURL_APP_TYPE_ARGS[@]+"${CURL_APP_TYPE_ARGS[@]}"} \
  ${CURL_AGENT_ARGS[@]+"${CURL_AGENT_ARGS[@]}"} \
  ${CURL_PREVIEW_ARGS[@]+"${CURL_PREVIEW_ARGS[@]}"} \
  ${CURL_GUARD_ARGS[@]+"${CURL_GUARD_ARGS[@]}"} \
  -H "X-App-Name: ${APP_NAME}" \
  -H "X-App-Version: ${VERSION}" \
  -F "source=@${TARBALL}")

echo "==> Response:"
echo "$RESPONSE"
rm -f "$TARBALL"

if ! echo "$RESPONSE" | grep -q '"success":true'; then
  # Every error carries a machine-readable `code` and a `next` step. The
  # next step is what to do about it, so it is printed last.
  CODE=$(echo "$RESPONSE" | json_field code)
  NEXT=$(echo "$RESPONSE" | json_field next)
  if [[ -n "$CODE" ]]; then
    echo "==> Deploy failed (code: ${CODE})."
  else
    echo "==> Deploy failed — inspect the response above before retrying."
  fi
  if [[ "$CODE" == "live_has_newer_code" ]]; then
    # Nothing was deployed: say who changed what, so it can be told to the person.
    echo "==> $(echo "$RESPONSE" | json_field error)"
    echo "$RESPONSE" | node -e '
      try {
        const r = JSON.parse(require("fs").readFileSync(0));
        const c = r.changes;
        if (c && c.files && c.files.length) {
          console.log("==> What changed on the live app since your code was made:");
          for (const f of c.files) console.log(`    ${f.status} ${f.path}`);
          if (c.moreFiles) console.log(`    ...and ${c.moreFiles} more`);
        }
      } catch {}
    ' 2>/dev/null || true
  fi
  if [[ -n "$NEXT" ]]; then
    echo "==> Next:"
    echo "$NEXT"
  else
    echo "    Error codes and fixes: https://embarko.ai/docs/errors"
  fi
  # A new app, a personal key, several workspaces: the person picks one.
  if [[ "$CODE" == "workspace_required" ]]; then
    echo "==> Workspaces (ask the person which, then run again with EMBARKO_WORKSPACE_ID=<id>):"
    echo "$RESPONSE" | node -e '
      for (const w of JSON.parse(require("fs").readFileSync(0)).workspaces || []) console.log(`- ${w.name}: EMBARKO_WORKSPACE_ID=${w.id}${w.default ? " (the key was made here)" : ""}`);
    ' 2>/dev/null || true
  fi
  exit 1
fi

# The app's stable id (app.id), kept in embarko.json so the next deploy
# reaches this same app even after it is renamed in the dashboard — the
# deploy service reads it from the uploaded file. Written as soon as the
# app exists, before the build finishes, since a failed build still made it.
# Other keys in the file are kept as they are.
APP_ID=$(echo "$RESPONSE" | json_field app.id)
if [[ -n "$APP_ID" ]]; then
  SAVED=$(node -e '
    const fs = require("fs"), file = process.argv[1], id = process.argv[2];
    let config = {};
    if (fs.existsSync(file)) config = JSON.parse(fs.readFileSync(file, "utf8"));
    if (config.appId === id) process.exit(0);
    const previous = config.appId;
    config.appId = id;
    fs.writeFileSync(file, JSON.stringify(config, null, 2) + "\n");
    console.log(previous ? "updated" : "saved");
  ' "$APP_DIR/embarko.json" "$APP_ID" 2>/dev/null || echo "failed")
  case "$SAVED" in
    saved|updated) echo "==> Wrote appId to embarko.json (${SAVED}): commit it with the app, so every later deploy reaches this app." ;;
    failed) echo "==> Could not write appId to embarko.json. Add \"appId\": \"${APP_ID}\" to it by hand." ;;
  esac
fi

# Things changed outside this deploy (e.g. the app was renamed in the
# dashboard): the deploy still reached the right app, but the agent should
# know what it is called now.
NOTICES=$(echo "$RESPONSE" | node -e '
  try { for (const n of JSON.parse(require("fs").readFileSync(0)).notices || []) console.log(`- [${n.code}] ${n.detail}`); } catch {}
' 2>/dev/null || true)
if [[ -n "$NOTICES" ]]; then
  echo "==> Changed outside this deploy:"
  echo "$NOTICES"
fi

# The keep-this-app link, present only when this deploy CREATED a temporary
# app: a one-time code the person uses to claim it by signing in, no
# redeploy needed. It is in THIS reply and no other — the status replies
# polled below never carry it — so it is read here and printed last, once
# the app is live, as the thing to hand to the person.
CLAIM_URL=$(echo "$RESPONSE" | json_field links.claim)
print_claim_link() {
  if [[ -n "$CLAIM_URL" ]]; then
    echo "==> Keep it (give this link to the user; they open it and sign in):"
    echo "$CLAIM_URL"
  fi
}

# Runs every schedule once, now that the app is live, and prints each
# outcome — the check that a schedule actually works. Only when the app's
# embarko.json lists schedules (the reply then has links.runSchedules). They
# are applied as the app goes live, so a first "no_schedules" is retried.
RUN_SCHEDULES_URL=$(echo "$RESPONSE" | json_field links.runSchedules)
run_schedules_once() {
  [[ -z "$RUN_SCHEDULES_URL" ]] && return 0
  local base="${DEPLOY_URL%/apps}" reply="" runs=""
  for _ in 1 2 3 4 5; do
    reply=$(curl -sS -X POST ${CURL_AUTH_ARGS[@]+"${CURL_AUTH_ARGS[@]}"} "$RUN_SCHEDULES_URL")
    [[ "$(echo "$reply" | json_field code)" != "no_schedules" ]] && break
    sleep 3
  done
  runs=$(echo "$reply" | node -e '
    const r = JSON.parse(require("fs").readFileSync(0));
    for (const x of r.runs || []) console.log(`${x.path}\t${x.statusUrl || ""}`);
  ' 2>/dev/null || true)
  if [[ -z "$runs" ]]; then
    echo "==> Could not start the schedules' test run:"
    echo "$reply"
    return 1
  fi
  local failed=0 path url run outcome
  echo "==> Running each schedule once to check it works..."
  while IFS=$'\t' read -r path url; do
    if [[ -z "$url" ]]; then echo "    ${path}: already running, not started again"; continue; fi
    for _ in $(seq 1 70); do
      run=$(curl -sS ${CURL_AUTH_ARGS[@]+"${CURL_AUTH_ARGS[@]}"} "${base}${url}")
      [[ "$(echo "$run" | json_field terminal)" == "true" ]] && break
      sleep 5
    done
    outcome=$(echo "$run" | json_field outcome)
    if [[ "$outcome" == "ok" ]]; then
      echo "    ${path}: ok ($(echo "$run" | json_field httpStatus)) $(echo "$run" | json_field responseExcerpt | head -c 200)"
    else
      failed=1
      echo "    ${path}: ${outcome:-no result} — $(echo "$run" | json_field error) $(echo "$run" | json_field responseExcerpt | head -c 200)"
    fi
  done <<< "$runs"
  if [[ "$failed" == "1" ]]; then
    echo "==> The app is live, but a schedule's test run failed. Fix that route (it must answer 2xx and accept Authorization: Bearer \$CRON_SECRET), then deploy again."
    return 1
  fi
}

# Warnings the deploy reply carried (embarko.json problems, in-process
# timers...). Printed after "Live" so they
# aren't lost above the polling.
WARNINGS=$(echo "$RESPONSE" | node -e '
  try { for (const w of JSON.parse(require("fs").readFileSync(0)).warnings || []) console.log(`- [${w.code}] ${w.detail}`); } catch {}
' 2>/dev/null || true)
print_warning() {
  if [[ -n "$WARNINGS" ]]; then
    echo "==> Warnings (fix before telling the user it's done):"
    echo "$WARNINGS"
  fi
}

# Once the app is live: note which live version this folder now matches, so
# the next deploy from it is checked against what is live then (the guard in
# https://embarko.ai/docs/source.md). Never for a preview or a temporary app.
# Failing to write it is only said, never an error: the deploy worked.
save_base() {
  [[ -n "${EMBARKO_PREVIEW:-}" || -z "${DEPLOY_TOKEN:-}" ]] && return 0
  local id
  id=$(echo "$RESPONSE" | json_field app.deploymentId)
  [[ "$id" =~ ^[A-Za-z0-9_-]{1,64}$ ]] || return 0
  if printf '%s\n' "$id" > "$APP_DIR/.embarko-base" 2>/dev/null; then
    echo "==> Wrote .embarko-base (the live version this code is): commit it with the app, so whoever deploys next is checked against it."
  else
    echo "==> Could not write .embarko-base in ${APP_DIR}. The next deploy from here will not be checked against what is live."
  fi
}

# A static site usually publishes while the request waits, so the reply can
# already say "live": report it and stop, no polling needed.
if [[ "$(echo "$RESPONSE" | json_field status)" == "live" ]]; then
  echo "==> Deploy succeeded."
  save_base
  NEXT=$(echo "$RESPONSE" | json_field next)
  [[ -n "$NEXT" ]] && { echo "==> Next:"; echo "$NEXT"; }
  APP_URL=$(echo "$RESPONSE" | json_field links.app)
  [[ -n "$APP_URL" ]] && { echo "==> Live:"; echo "$APP_URL"; }
  print_claim_link
  print_warning
  exit 0
fi

# Accepted (202), not live yet: the build runs in the background. Poll the
# status link until the app is live or has failed, rather than reporting
# success off the 202 alone. Every URL a reply carries is under `links`.
STATUS_URL=$(echo "$RESPONSE" | json_field links.status)
KIND=$(echo "$RESPONSE" | json_field app.kind)

if [[ -z "$STATUS_URL" ]]; then
  echo ""
  echo "==> Deploy accepted, but no status link in the response — verify the app is actually running before considering this complete."
  exit 0
fi

# A static site is published in a second or two; a build takes minutes.
POLL_SECONDS=10
[[ "$KIND" == "static" ]] && POLL_SECONDS=2
MAX_POLLS=$(( 600 / POLL_SECONDS ))

echo ""
echo "==> Deploy accepted — polling ${STATUS_URL}..."
for _ in $(seq 1 "$MAX_POLLS"); do
  STATUS_RESPONSE=$(curl -sS ${CURL_AUTH_ARGS[@]+"${CURL_AUTH_ARGS[@]}"} "$STATUS_URL")
  STATUS=$(echo "$STATUS_RESPONSE" | json_field status)
  NEXT=$(echo "$STATUS_RESPONSE" | json_field next)
  case "$STATUS" in
    live)
      echo "==> Deploy succeeded."
      save_base
      # The reply's `next` says what to do now — for an app deployed
      # without a token, that is how to claim it before it is deleted.
      if [[ -n "$NEXT" ]]; then
        echo "==> Next:"
        echo "$NEXT"
      fi
      # Printed on its own line, last: the one thing to report back. The
      # app's address only appears once it is live, as links.app.
      APP_URL=$(echo "$STATUS_RESPONSE" | json_field links.app)
      if [[ -n "$APP_URL" ]]; then
        echo "==> Live:"
        echo "$APP_URL"
      fi
      print_claim_link
      print_warning
      run_schedules_once || exit 1
      exit 0
      ;;
    failed|crashed)
      echo "==> Deploy ${STATUS}."
      LOGS_URL=$(echo "$STATUS_RESPONSE" | json_field links.logs)
      if [[ -n "$LOGS_URL" ]]; then
        echo "==> Logs (${LOGS_URL}):"
        curl -sS ${CURL_AUTH_ARGS[@]+"${CURL_AUTH_ARGS[@]}"} "$LOGS_URL"
        echo ""
      fi
      [[ -n "$NEXT" ]] && { echo "==> Next:"; echo "$NEXT"; }
      exit 1
      ;;
    not_deployed)
      echo "==> Nothing is running under this name."
      [[ -n "$NEXT" ]] && { echo "==> Next:"; echo "$NEXT"; }
      exit 1
      ;;
  esac
  sleep "$POLL_SECONDS"
done

echo "==> Still not live after 10 minutes of polling — check ${STATUS_URL} manually before assuming something is wrong."
exit 1
