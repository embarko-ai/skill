#!/usr/bin/env bash
# The stale-deploy guard in scripts/deploy.sh, with a fake curl on the PATH:
# what the script sends, when it writes .embarko-base, how it reports a
# refusal, and `pull`. Run: bash tests/deploy-guard-test.sh
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
DEPLOY="$HERE/scripts/deploy.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"; mkdir -p "$HOME"
export FAKE_LOG="$WORK/curl.log"
export FAKE_TAR="$WORK/uploaded.tar.gz"
unset DEPLOY_TOKEN EMBARKO_PREVIEW EMBARKO_OVERWRITE_LIVE CLAUDECODE EMBARKO_AGENT_NAME

mkdir -p "$WORK/bin"
cat > "$WORK/bin/curl" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
out=""; src=""; prev=""; url=""
for a in "$@"; do
  [[ "$prev" == "-o" ]] && out="$a"
  [[ "$a" == source=@* ]] && src="${a#source=@}"
  [[ "$a" == https://* ]] && url="$a"
  prev="$a"
done
case "$url" in
  https://ship.embarko.ai/apps) [[ -n "$out" ]] && exit 0   # the connectivity probe
    cp "$src" "$FAKE_TAR" 2>/dev/null; printf '%s' "$FAKE_DEPLOY_REPLY";;
  */api/apps/*/source) printf '%s' "$FAKE_SOURCE_REPLY";;
  https://download.test/*) cp "$FAKE_PULL_TAR" "$out";;
  */status) printf '%s' "$FAKE_STATUS_REPLY";;
  *) printf '{}';;
esac
FAKE
chmod +x "$WORK/bin/curl"
export PATH="$WORK/bin:$PATH"

pass=0; fail=0
ok()   { pass=$((pass+1)); echo "ok   - $1"; }
bad()  { fail=$((fail+1)); echo "FAIL - $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; echo "       condition: $2"; fi; }

newapp() { APP="$WORK/app-$1"; rm -rf "$APP"; mkdir -p "$APP"; echo '{"name":"guarded"}' > "$APP/package.json"; echo 'x' > "$APP/index.js"; : > "$FAKE_LOG"; rm -f "$FAKE_TAR"; }
LIVE='{"success":true,"status":"live","app":{"name":"guarded","id":"app1","deploymentId":"dep_new"},"links":{"app":"https://guarded.embarko.app"}}'
export DEPLOY_TOKEN=tok

# 1. first deploy: no marker, no base header; success writes the marker
newapp 1; export FAKE_DEPLOY_REPLY="$LIVE"
out=$(bash "$DEPLOY" "$APP" guarded v1 2>&1); code=$?
check "a deploy with no marker exits 0"                      '[[ $code -eq 0 ]]'
check "no marker: no X-Base-Deployment header"               '! grep -q "X-Base-Deployment" "$FAKE_LOG"'
check "success writes the marker from app.deploymentId"      '[[ "$(cat "$APP/.embarko-base")" == "dep_new" ]]'
check "and says so"                                           'grep -q "Wrote .embarko-base" <<<"$out"'

# 2. a marker is sent as the base header, and is not uploaded
newapp 2; echo "dep_old" > "$APP/.embarko-base"
bash "$DEPLOY" "$APP" guarded v2 >/dev/null 2>&1
check "marker: X-Base-Deployment carries its id"             'grep -q "X-Base-Deployment: dep_old" "$FAKE_LOG"'
check "the marker is left out of the upload"                 '! tar -tzf "$FAKE_TAR" | grep -q "embarko-base"'
check "the code itself is uploaded"                          'tar -tzf "$FAKE_TAR" | grep -q "index.js"'
check "and the marker moves to the new live version"         '[[ "$(cat "$APP/.embarko-base")" == "dep_new" ]]'

# 3. refused: nothing written, who/what shown, next step printed, exit 1
newapp 3; echo "dep_old" > "$APP/.embarko-base"
export FAKE_DEPLOY_REPLY='{"error":"The live version of \"guarded\" is newer than the code you deployed. Ash put v2 live after v1.","code":"live_has_newer_code","live":{"version":"v2","by":"Ash"},"base":{"version":"v1"},"changes":{"files":[{"path":"src/login.js","status":"changed"},{"path":"views/new.ejs","status":"added"}],"moreFiles":3},"next":"Nothing was deployed. Get the live code first."}'
out=$(bash "$DEPLOY" "$APP" guarded v3 2>&1); code=$?
check "a refusal exits 1"                                     '[[ $code -eq 1 ]]'
check "it names the code"                                     'grep -q "live_has_newer_code" <<<"$out"'
check "it says who and which version"                         'grep -q "Ash put v2 live" <<<"$out"'
check "it lists the files that changed"                       'grep -q "changed src/login.js" <<<"$out" && grep -q "added views/new.ejs" <<<"$out" && grep -q "and 3 more" <<<"$out"'
check "it prints the next step last"                          'grep -q "Nothing was deployed. Get the live code first." <<<"$out"'
check "a refusal leaves the marker alone"                     '[[ "$(cat "$APP/.embarko-base")" == "dep_old" ]]'

# 4. the person's choice to overwrite is sent only when asked for
newapp 4; echo "dep_old" > "$APP/.embarko-base"; export FAKE_DEPLOY_REPLY="$LIVE"
bash "$DEPLOY" "$APP" guarded v4 >/dev/null 2>&1
check "no overwrite header by default"                        '! grep -q "X-Overwrite-Live" "$FAKE_LOG"'
: > "$FAKE_LOG"; EMBARKO_OVERWRITE_LIVE=1 bash "$DEPLOY" "$APP" guarded v4 >/dev/null 2>&1
check "EMBARKO_OVERWRITE_LIVE=1 sends X-Overwrite-Live: true" 'grep -q "X-Overwrite-Live: true" "$FAKE_LOG"'
: > "$FAKE_LOG"; EMBARKO_OVERWRITE_LIVE=yes bash "$DEPLOY" "$APP" guarded v4 >/dev/null 2>&1
check "anything but 1 does not overwrite"                     '! grep -q "X-Overwrite-Live" "$FAKE_LOG"'

# 5. a conflicted or garbled marker is not sent
newapp 5; printf '<<<<<<< HEAD\ndep_a\n=======\ndep_b\n>>>>>>> x\n' > "$APP/.embarko-base"
bash "$DEPLOY" "$APP" guarded v5 >/dev/null 2>&1
check "a git-conflicted marker is treated as no marker"       '! grep -q "X-Base-Deployment" "$FAKE_LOG"'
newapp 5b; echo 'not a valid id!' > "$APP/.embarko-base"
bash "$DEPLOY" "$APP" guarded v5 >/dev/null 2>&1
check "an invalid marker is not sent either"                  '! grep -q "X-Base-Deployment" "$FAKE_LOG"'

# 6. a preview sends no base and never writes the marker
newapp 6; echo "dep_old" > "$APP/.embarko-base"
EMBARKO_PREVIEW=new-look EMBARKO_PREVIEW_NOTE="x" bash "$DEPLOY" "$APP" guarded v6 >/dev/null 2>&1
check "a preview sends no base header"                        '! grep -q "X-Base-Deployment" "$FAKE_LOG"'
check "a preview leaves the marker as it was"                 '[[ "$(cat "$APP/.embarko-base")" == "dep_old" ]]'

# 7. anonymous (no key): nothing to protect, no marker written
newapp 7; unset DEPLOY_TOKEN
bash "$DEPLOY" "$APP" guarded v7 >/dev/null 2>&1
check "an anonymous deploy writes no marker"                  '[[ ! -e "$APP/.embarko-base" ]]'
export DEPLOY_TOKEN=tok

# 8. a build that fails writes nothing
newapp 8; echo "dep_old" > "$APP/.embarko-base"
export FAKE_DEPLOY_REPLY='{"success":true,"status":"building","app":{"name":"guarded","id":"app1","deploymentId":"dep_new","kind":"service"},"links":{"status":"https://ship.embarko.ai/apps/guarded/status"}}'
export FAKE_STATUS_REPLY='{"status":"failed","next":"Fix the build."}'
bash "$DEPLOY" "$APP" guarded v8 >/dev/null 2>&1; code=$?
check "a failed build exits 1"                                '[[ $code -eq 1 ]]'
check "and keeps the old marker"                              '[[ "$(cat "$APP/.embarko-base")" == "dep_old" ]]'
export FAKE_STATUS_REPLY='{"status":"live","links":{"app":"https://guarded.embarko.app"}}'
bash "$DEPLOY" "$APP" guarded v8 >/dev/null 2>&1; code=$?
check "a server app that goes live after polling writes it"   '[[ $code -eq 0 && "$(cat "$APP/.embarko-base")" == "dep_new" ]]'

# 9. pull
mkdir -p "$WORK/pulled-src/src"; echo 'live code' > "$WORK/pulled-src/src/a.js"; echo '{"appId":"app1"}' > "$WORK/pulled-src/embarko.json"
tar -czf "$WORK/pull.tar.gz" -C "$WORK/pulled-src" .
export FAKE_PULL_TAR="$WORK/pull.tar.gz"
export FAKE_SOURCE_REPLY='{"url":"https://download.test/x","deploymentId":"dep_live","version":"v7","filename":"guarded-v7.tar.gz"}'
cd "$WORK"
out=$(bash "$DEPLOY" pull guarded 2>&1); code=$?
check "pull exits 0"                                          '[[ $code -eq 0 ]]'
check "pull unpacks into ./<app>-live"                        '[[ "$(cat "$WORK/guarded-live/src/a.js")" == "live code" ]]'
check "pull writes the marker with the live version's id"     '[[ "$(cat "$WORK/guarded-live/.embarko-base")" == "dep_live" ]]'
check "pull sends the key"                                    'grep -q "Authorization: Bearer tok" "$FAKE_LOG"'
check "pull says what to do next"                             'grep -q "deploy from it" <<<"$out"'
out=$(bash "$DEPLOY" pull guarded 2>&1); code=$?
check "pull will not unpack over a folder that has files"     '[[ $code -eq 1 ]] && grep -q "already has files" <<<"$out"'
out=$(bash "$DEPLOY" pull guarded "$WORK/custom" 2>&1)
check "pull takes a folder"                                   '[[ -f "$WORK/custom/src/a.js" ]]'
export FAKE_SOURCE_REPLY='{"error":"Embarko does not have the code for this version.","code":"source_not_kept","next":"Deploy again."}'
out=$(bash "$DEPLOY" pull guarded "$WORK/none" 2>&1); code=$?
check "pull reports why when there is no code"                '[[ $code -eq 1 ]] && grep -q "source_not_kept" <<<"$out" && grep -q "Deploy again" <<<"$out"'
check "and leaves no folder behind"                           '[[ ! -e "$WORK/none" ]]'
unset DEPLOY_TOKEN
out=$(bash "$DEPLOY" pull guarded "$WORK/nokey" 2>&1); code=$?
check "pull without a key says so"                            '[[ $code -eq 1 ]] && grep -q "needs the Embarko key" <<<"$out"'
out=$(bash "$DEPLOY" pull 2>&1); code=$?
check "pull without an app name shows usage"                  '[[ $code -eq 1 ]] && grep -q "Usage: ./deploy.sh pull" <<<"$out"'

echo; echo "passed $pass, failed $fail"
[[ $fail -eq 0 ]]
