#!/usr/bin/env bash
# Weekly auto-deploy of the CI-published app images on the mainframe Pi, one app at a time.
# Installed as ~/.local/bin/auto-deploy, run by the systemd user timers auto-deploy.timer
# (Mon 10:30), auto-deploy-retry.timer (daily 13:30) and auto-deploy-report.timer (1st, 09:00).
#
#   auto-deploy [--dry-run] [APP...]   full run: deploy every app whose origin/main is ahead
#   auto-deploy --retry [--dry-run]    only the apps a safety gate skipped in the last run
#   auto-deploy report [--dry-run]     monthly dependency/deploy report (GitHub issue)
#   auto-deploy --check [APP...]       run the safety gates and smoke checks against what runs now
#   auto-deploy --list                 list app ids
#
# Per app: skip when the checkout has tracked changes, the running image already is origin/main's
# image, CI on origin/main did not succeed or publish ghcr.io/<owner>/<repo>:sha-<commit>, or a
# safety gate says no (StreamVault: recordings/playback; whitenoise-caster: casting). Otherwise run
# the app's own deploy script (--wait, time-capped), capture its rollback tag, smoke-check, and on
# failure roll back, re-check health and open a GitHub issue "Auto-deploy rolled back".
# Nothing is built here. Smoke containers run capped under claude-heavy.slice.
# Logs: ~/.local/state/auto-deploy/ (run-*.log, history.tsv; 8 weeks kept).
#
# Install (from ~/dotfiles/system/mainframe):
#   install -m 755 auto-deploy.sh ~/.local/bin/auto-deploy
#   install -m 644 auto-deploy.service auto-deploy.timer auto-deploy-retry.service \
#     auto-deploy-retry.timer auto-deploy-report.service auto-deploy-report.timer ~/.config/systemd/user/
#   systemctl --user daemon-reload
#   systemctl --user enable --now auto-deploy.timer auto-deploy-retry.timer auto-deploy-report.timer
# Pause: systemctl --user disable --now auto-deploy.timer auto-deploy-retry.timer
set -uo pipefail
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
umask 077

OWNER=christopherklint97
REPORT_REPO=$OWNER/renovate-config
STATE=${AUTO_DEPLOY_STATE:-$HOME/.local/state/auto-deploy}
KEEP_DAYS=56
SMOKE_CAPS=(--cgroup-parent=claude-heavy.slice --memory=1800m --cpus=1.5 --pids-limit=256)
ERR_RE='error|unhandled|uncaught|panic|fatal|traceback|ERR_DLOPEN|NODE_MODULE_VERSION|UnsafeSeam|Recording HLS failed'
RELAY_UA='StationHarbor local relay/0.1' # SomaFM answers curl's default UA with 403
RELAY_STREAMS=(http://ice1.somafm.com/groovesalad-128-mp3 http://ice2.somafm.com/dronezone-128-mp3)

# id | GitHub repo | prod checkout | container | local image name | rollback tag regex | health URL | deploy cap (s)
APPS=(
	"betplan|betplan|$HOME/services/betplan|betplan|betplan|^rollback-[0-9]{8}-[0-9]{6}$|http://127.0.0.1:3230/health|900"
	"vinted-assistant|vinted-assistant|$HOME/services/vinted-assistant|vinted-assistant|vinted-assistant|^rollback-[0-9]{8}-[0-9]{6}$|http://127.0.0.1:3240/health|900"
	"recipes|recipes|$HOME/services/recipes|recipes|recipes|^rollback-deploy-|http://127.0.0.1:3200/api/health|900"
	"stationharbor|stationharbor|$HOME/stationharbor|stationharbor|stationharbor|^rollback-deploy-|http://127.0.0.1:3004/api/health|900"
	"stal|stal|$HOME/services/stal|stal|stal|^rollback-deploy-|http://127.0.0.1:3290/api/health|900"
	"springbud|springbud|$HOME/services/springbud|springbud|springbud|^rollback-deploy-|http://127.0.0.1:3310/healthz|900"
	"fjader|fjader|$HOME/services/fjader|fjader|fjader|^rollback-deploy-|http://127.0.0.1:3320/healthz|900"
	"tala|tala|$HOME/tala|tala|tala|^rollback-deploy-|http://127.0.0.1:3330/api/health|900"
	"candor|candor|$HOME/candor|candor|candor|^rollback-deploy-|http://127.0.0.1:3340/api/health|900"
	"familjen-ab|familjen-ab|$HOME/services/familjen-ab|familjen-ab|familjen-ab|^rollback-deploy-|http://127.0.0.1:3220/api/health|900"
	"whitenoise-caster|whitenoise-caster|$HOME/services/whitenoise-caster|whitenoise-caster-app-1|whitenoise-caster|^rollback-deploy-|http://127.0.0.1:8080/|900"
	"streamvault|streamvault|$HOME/services/streamvault-production|streamvault-server|streamvault-server|^rollback-[0-9]{8}-[0-9]{6}$|http://127.0.0.1:3002/api/health|1500"
)

mode=full dry=0 only=()
case "${1:-}" in report) mode=report; shift ;; esac
while [ $# -gt 0 ]; do
	case "$1" in
	--dry-run | -n) dry=1 ;;
	--retry) [ "$mode" = report ] || mode=retry ;;
	--check) mode=check dry=1 ;;
	--list) for a in "${APPS[@]}"; do echo "${a%%|*}"; done; exit 0 ;;
	-h | --help) sed -n '2,25p' "$0"; exit 0 ;;
	-*) echo "unknown option: $1" >&2; exit 2 ;;
	*) only+=("$1") ;;
	esac
	shift
done

mkdir -p "$STATE/reports" "$STATE/rolled-back"
RUN_ID=$(date +%Y%m%d-%H%M%S)
LOG="$STATE/run-$RUN_ID-$mode$([ "$dry" = 1 ] && echo -dry).log"
exec > >(tee -a "$LOG") 2>&1

ts() { date '+%F %T'; }
log() { printf '%s %s\n' "$(ts)" "$*"; }
# Strip colour codes and anything that looks like a credential before text leaves the host.
redact() {
	sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g
		s#(://)[^/@ ]+:[^/@ ]+@#\1<redacted>@#g
		s#(/audio/)[^/ ]+#\1<redacted>#g
		s#((authorization|cookie)"?[=: ]+).*#\1<redacted>#Ig
		s#(bearer|basic) +[A-Za-z0-9._~+/=-]+#\1 <redacted>#Ig
		s#((token|secret|passw(or)?d|api[_-]?key|authorization|cookie|bearer|session)[^=: ]*"?[=: ]+"?)[^ ",;]+#\1<redacted>#Ig'
}
record() { [ "$dry" = 1 ] || printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -Iseconds)" "$mode" "$1" "$2" "$3" "$4" "$5" >>"$STATE/history.tsv"; }

prune() {
	find "$STATE" -maxdepth 1 -name 'run-*.log' -mtime +$KEEP_DAYS -delete 2>/dev/null
	find "$STATE/reports" -name '*.md' -mtime +400 -delete 2>/dev/null
	if [ -f "$STATE/history.tsv" ]; then
		local cutoff
		cutoff=$(date -d "-$KEEP_DAYS days" -Iseconds)
		awk -F'\t' -v c="$cutoff" '$1 >= c' "$STATE/history.tsv" >"$STATE/history.tsv.tmp" && mv "$STATE/history.tsv.tmp" "$STATE/history.tsv"
	fi
}

preflight() {
	local ok=0
	if docker info --format '{{.ServerVersion}}' >/dev/null 2>&1; then log "env: docker $(docker version --format '{{.Server.Version}}' 2>/dev/null) ok"; else log "env: docker NOT usable"; ok=1; fi
	if gh auth status >/dev/null 2>&1; then log "env: gh $(gh --version | awk 'NR==1{print $3}') authenticated"; else log "env: gh NOT authenticated"; ok=1; fi
	return $ok
}

# --- registry / CI helpers ------------------------------------------------------------------
# Config digest of the linux/arm64 image behind a tag. With the classic docker image store this
# equals the local image ID, so it identifies which commit a running container is on.
remote_config() {
	local ref=$1 repo=${1%:*} raw out
	raw=$(docker buildx imagetools inspect "$ref" --raw 2>/dev/null) || return 1
	out=$(python3 -I -c '
import json, sys
m = json.load(sys.stdin)
if "manifests" in m:
    for x in m["manifests"]:
        p = x.get("platform") or {}
        if p.get("os") == "linux" and p.get("architecture") == "arm64":
            print("M", x["digest"]); break
else:
    print("C", m["config"]["digest"])' <<<"$raw") || return 1
	case "$out" in
	C\ *) echo "${out#C }" ;;
	M\ *)
		raw=$(docker buildx imagetools inspect "$repo@${out#M }" --raw 2>/dev/null) || return 1
		python3 -I -c 'import json,sys; print(json.load(sys.stdin)["config"]["digest"])' <<<"$raw"
		;;
	*) return 1 ;;
	esac
}

# success | running | failed:<conclusion> | none
ci_state() {
	gh run list -R "$OWNER/$1" --workflow ci.yml --commit "$2" -L 10 --json status,conclusion,event 2>/dev/null |
		python3 -I -c '
import json, sys
runs = [r for r in json.load(sys.stdin) if r["event"] in ("push", "workflow_dispatch")]
if any(r["conclusion"] == "success" for r in runs): print("success")
elif any(r["status"] != "completed" for r in runs): print("running")
elif runs: print("failed:" + (runs[0]["conclusion"] or "unknown"))
else: print("none")' 2>/dev/null || echo none
}

container_image() { docker inspect -f '{{.Image}}' "$1" 2>/dev/null; }

# --- HTTP smoke helpers --------------------------------------------------------------------
FAILS=()
fail() { FAILS+=("$*"); log "  FAIL $*"; }
pass() { log "  ok   $*"; }

# http_check LABEL URL CODE_REGEX [BODY_REGEX] [HEADER_REGEX]; retries 3x. Extra curl config
# (auth headers) comes from $CURL_CFG via stdin, never argv.
http_check() {
	local label=$1 url=$2 want=$3 body_re=${4:-} hdr_re=${5:-} code="" i tmp
	tmp=$(mktemp -d)
	for i in 1 2 3; do
		code=$(printf '%s\n' "${CURL_CFG:-}" | curl -s -K - --max-time 15 -o "$tmp/body" -D "$tmp/hdr" -w '%{http_code}' "$url" 2>/dev/null) || true
		if [[ "$code" =~ $want ]] &&
			{ [ -z "$body_re" ] || grep -qE "$body_re" "$tmp/body"; } &&
			{ [ -z "$hdr_re" ] || grep -qiE "$hdr_re" "$tmp/hdr"; }; then
			pass "$label ($code)"
			rm -rf "$tmp"
			return 0
		fi
		[ "$i" = 3 ] || sleep 5
	done
	local why="got $code"
	[[ "$code" =~ $want ]] && [ -n "$body_re" ] && ! grep -qE "$body_re" "$tmp/body" && why="$why, body lacks /$body_re/"
	[[ "$code" =~ $want ]] && [ -n "$hdr_re" ] && ! grep -qiE "$hdr_re" "$tmp/hdr" && why="$why, header lacks /$hdr_re/"
	fail "$label: $url expected $want, $why"
	rm -rf "$tmp"
	return 1
}

health_ok() { # URL [body regex]
	local body
	body=$(curl -sf --max-time 5 "$1" 2>/dev/null) || return 1
	[ -z "${2:-}" ] || grep -qE "$2" <<<"$body"
}

# A hashed asset the current page references must be served immutable; an unknown one is a 404;
# an asset only the previous build shipped (DATA_DIR/asset-archive) must still be served.
asset_checks() {
	local name=$1 base=$2 page=$3 asset archived
	asset=$(curl -s --max-time 10 "$base$page" | grep -oE '/assets/[^"]+\.js' | head -1)
	# Stål's /login is self-contained; then take any file the new build ships.
	[ -n "$asset" ] || asset=$(docker exec "$name" sh -c 'cd /app/.output/public/assets && ls *.js 2>/dev/null | head -1' 2>/dev/null | sed 's#^#/assets/#')
	if [ -n "$asset" ] && [ "$asset" != /assets/ ]; then
		http_check "hashed asset" "$base$asset" '^200$' '' 'cache-control: *public, *max-age=31536000, *immutable'
	else
		fail "hashed asset: none referenced by $page or shipped in /app/.output/public/assets"
	fi
	http_check "unknown asset 404" "$base/assets/auto-deploy-missing-$RANDOM.js" '^404$'
	archived=$(docker exec "$name" sh -c 'cd /data/asset-archive 2>/dev/null || exit 0
		for f in *.js; do [ -f "$f" ] || continue; [ -e "/app/.output/public/assets/$f" ] || { echo "$f"; break; }; done' 2>/dev/null)
	if [ -n "$archived" ]; then
		http_check "archived asset ($archived)" "$base/assets/$archived" '^200$'
	else
		log "  note archived asset: none in /data/asset-archive that the new build lacks; not checked"
	fi
}

logs_check() { # container since-epoch
	local hits
	# Springbud's per-note outcomes (a failed agent run or push) are user-level, not deploy faults.
	hits=$(docker logs --since "$2" "$1" 2>&1 | grep -iE "$ERR_RE" | grep -v '/api/health' |
		grep -vE '"msg":"(note failed|push failed)"' | head -20)
	if [ -n "$hits" ]; then
		fail "error lines in docker logs since deploy: $(wc -l <<<"$hits") (first: $(head -1 <<<"$hits" | redact | cut -c1-200))"
	else
		pass "no error lines in docker logs since deploy"
	fi
}

whitenoise_auth() { # curl config with basic auth from config.yaml's auth block (never printed)
	python3 -I - "$HOME/services/whitenoise-caster/config.yaml" <<'PY' 2>/dev/null
import re, sys
vals, inside = {}, False
for line in open(sys.argv[1], encoding="utf-8"):
    if re.match(r"^auth:\s*$", line):
        inside = True
        continue
    if inside and re.match(r"^\S", line):
        break
    m = re.match(r"^\s+(username|password):\s*(.*?)\s*$", line) if inside else None
    if m:
        v = m.group(2)
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
            v = v[1:-1]
        vals[m.group(1)] = v
if vals.get("username"):
    u = (vals["username"] + ":" + vals.get("password", "")).replace("\\", "\\\\").replace('"', '\\"')
    print(f'user = "{u}"')
PY
}

streamvault_token() { # API token from the running container's env (never printed)
	docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' streamvault-server 2>/dev/null | sed -n 's/^STREAMVAULT_AUTH_TOKEN=//p' | head -1
}
streamvault_auth() { # curl config for the token
	local token
	token=$(streamvault_token)
	[ -z "$token" ] || printf 'header = "X-StreamVault-Token: %s"\n' "$token"
}

smoke() { # id container since-epoch
	local id=$1 c=$2 since=$3
	FAILS=()
	case "$id" in
	familjen-ab)
		local b=http://127.0.0.1:3220
		http_check "/api/health" "$b/api/health" '^200$' '"ok": *true'
		http_check "/" "$b/" '^200$'
		http_check "/auth" "$b/auth" '^200$' '' 'cache-control: *no-store'
		http_check "/pricing" "$b/pricing" '^301$'
		http_check "/sw.js" "$b/sw.js" '^200$' '' 'cache-control: *no-cache'
		asset_checks "$c" "$b" /auth
		;;
	stal)
		local b=http://127.0.0.1:3290
		http_check "/api/health" "$b/api/health" '^200$' '"ok": *true'
		http_check "/login" "$b/login" '^200$' '' 'content-security-policy:'
		http_check "/ redirects" "$b/" '^30[1-8]$'
		http_check "/sw.js" "$b/sw.js" '^200$'
		asset_checks "$c" "$b" /login
		;;
	tala)
		# It only answers requests that came through Tailscale.
		local b=http://127.0.0.1:3330 CURL_CFG='header = "Tailscale-User-Login: auto-deploy"'
		http_check "/api/health" "$b/api/health" '^200$' '"ok": *true'
		http_check "/ (app shell)" "$b/" '^200$' '<title>Tala'
		http_check "/sw.js" "$b/sw.js" '^200$'
		;;
	candor)
		# The page and everything in it are only for the owner's login. deploy.sh and CI try the rest.
		local b=http://127.0.0.1:3340
		http_check "/api/health" "$b/api/health" '^200$' '"ok": *true'
		http_check "/ is closed without a login" "$b/" '^403$'
		http_check "/api/export is closed without a login" "$b/api/export" '^403$'
		;;
	fjader)
		# Static PWA; deploy.sh already ran scripts/check-deploy.ts (headers, precache, 404s).
		local b=http://127.0.0.1:3320
		http_check "/healthz" "$b/healthz" '^200$' '"ok": *true'
		http_check "/ (app shell)" "$b/" '^200$' '<title>Fj'
		http_check "unknown asset 404" "$b/assets/auto-deploy-missing-$RANDOM.js" '^404$'
		;;
	springbud)
		local b=http://127.0.0.1:3310
		http_check "/healthz" "$b/healthz" '^200$' '"ok": *true'
		http_check "/ (web recorder)" "$b/" '^200$' '<title>Springbud</title>' "content-security-policy: *default-src 'none'"
		http_check "/manifest.webmanifest" "$b/manifest.webmanifest" '^200$' '"name": *"Springbud"'
		http_check "/v1/notes without auth" "$b/v1/notes" '^401$'
		;;
	vinted-assistant)
		local b=http://127.0.0.1:3240
		http_check "/health" "$b/health" '^200$' '"ok": *true'
		http_check "/login" "$b/login" '^200$'
		http_check "/ redirects" "$b/" '^30[1-8]$'
		http_check "/manifest.webmanifest" "$b/manifest.webmanifest" '^200$'
		;;
	recipes)
		local b=http://127.0.0.1:3200
		http_check "/api/health" "$b/api/health" '^200$' '"ok": *true'
		http_check "/login (SSR)" "$b/login" '^200$' '<title>Recipes</title>'
		http_check "/ redirects" "$b/" '^30[1-8]$'
		http_check "/sw.js" "$b/sw.js" '^200$'
		http_check "/manifest.webmanifest" "$b/manifest.webmanifest" '^200$' '"start_url": *"/week"'
		;;
	stationharbor)
		local b=http://127.0.0.1:3004 u e code="" tmp ok=0
		http_check "/api/health" "$b/api/health" '^200$'
		http_check "/" "$b/" '^200$'
		http_check "/manifest.webmanifest" "$b/manifest.webmanifest" '^200$'
		tmp=$(mktemp -d)
		for u in "${RELAY_STREAMS[@]}"; do
			# Only a stream the host itself can reach says anything about the relay. Streams never
			# end, so curl times out, but it still reports the status code.
			[ "$(curl -s -A "$RELAY_UA" --max-time 3 -o /dev/null -w '%{http_code}' "$u" 2>/dev/null)" = 200 ] || continue
			e=$(python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$u")
			code=$(curl -s --max-time 6 -o "$tmp/body" -D "$tmp/hdr" -w '%{http_code}' "$b/api/relay?url=$e" 2>/dev/null)
			if [ "$code" = 200 ] && grep -qi '^x-stationharbor-relay:' "$tmp/hdr" && [ "$(stat -c %s "$tmp/body")" -gt 16384 ]; then
				pass "relay $u ($(stat -c %s "$tmp/body") bytes in 6s)"
				ok=1
				break
			fi
			ok=2
		done
		rm -rf "$tmp"
		case $ok in
		0) log "  note relay: no test stream reachable from the host; not checked" ;;
		2) fail "relay: /api/relay returned $code or too little audio for a stream the host can reach" ;;
		esac
		;;
	whitenoise-caster)
		local b=http://127.0.0.1:8080
		http_check "/" "$b/" '^200$'
		http_check "/manifest.json" "$b/manifest.json" '^200$'
		http_check "/app.js" "$b/app.js" '^200$'
		http_check "/api/status without auth" "$b/api/status" '^401$'
		CURL_CFG=$(whitenoise_auth) http_check "/api/status" "$b/api/status" '^200$' '"state"'
		;;
	betplan)
		local b=http://127.0.0.1:3230
		http_check "/health" "$b/health" '^200$' '"ok": *true'
		http_check "/" "$b/" '^200$'
		http_check "/rules" "$b/rules" '^200$'
		http_check "/bets" "$b/bets" '^200$'
		http_check "/status" "$b/status" '^200$'
		;;
	streamvault)
		local b=http://127.0.0.1:3002 img rc
		http_check "/api/health" "$b/api/health" '^200$' '"ok": *true.*"database": *"ok"'
		http_check "/" "$b/" '^200$'
		http_check "/manifest.webmanifest" "$b/manifest.webmanifest" '^200$'
		CURL_CFG=$(streamvault_auth) http_check "/api/recordings (DB read)" "$b/api/recordings?limit=1" '^200$' '"recordings"'
		# Native media gate from the deployed image: no network, no data mounts, capped.
		img=$(container_image "$c")
		timeout --kill-after=10s 600 docker run --rm --name "auto-deploy-smoke-$$" --network none "${SMOKE_CAPS[@]}" \
			"$img" /usr/bin/python3 scripts/smoke-native-media.py >"$STATE/native-media-$RUN_ID.txt" 2>&1
		rc=$?
		docker rm -f "auto-deploy-smoke-$$" >/dev/null 2>&1
		if [ $rc = 0 ]; then pass "native media gate"; rm -f "$STATE/native-media-$RUN_ID.txt"; else fail "native media gate: exit $rc (output in $STATE/native-media-$RUN_ID.txt)"; fi
		;;
	esac
	logs_check "$c" "$since"
	[ ${#FAILS[@]} = 0 ]
}

# --- safety gates --------------------------------------------------------------------------
GATE_MSG=""
gate() { # id container -> 0 deploy allowed, 1 skip (GATE_MSG says why)
	local id=$1 c=$2
	GATE_MSG=""
	case "$id" in
	streamvault)
		local playback rec
		# Any request other than the health probe, or stream/HLS/live activity, in the last 15 min.
		playback=$(docker logs --since 15m "$c" 2>&1 | grep -E '\] (GET|POST|PUT|PATCH|DELETE|HEAD) |Stream proxy|iOS HLS|HLS\[|[Ll]ive (packet|session|stream)|playback' |
			grep -vE '\] (GET|HEAD) /api/health' | wc -l)
		if [ "$playback" -gt 0 ]; then
			GATE_MSG="playback/API activity in the last 15 min ($playback log lines)"
			return 1
		fi
		# Same API deploy-pi.sh uses: recording/finalizing now, or scheduled to start within 60 min.
		# Rule-based recordings are materialised from the EPG hourly, so they show up as scheduled.
		local rc=0
		rec=$(TOKEN=$(streamvault_token) python3 -I - <<'PY'
import json, os, sys, time, urllib.request
token = os.environ.get("TOKEN", "")
def get(status, offset=0):
    req = urllib.request.Request(f"http://127.0.0.1:3002/api/recordings?status={status}&limit=200&offset={offset}")
    if token:
        req.add_header("X-StreamVault-Token", token)
    with urllib.request.urlopen(req, timeout=10) as res:
        return json.load(res)["recordings"]
try:
    busy = [r["status"] + ": " + (r.get("title") or "?") for s in ("recording", "finalizing") for r in get(s)]
    now = time.time() * 1000
    offset = 0
    while offset <= 5000:
        page = get("scheduled", offset)
        for r in page:
            if r["start_time"] <= now + 3600 * 1000 and r["end_time"] > now:
                busy.append("scheduled in %d min: %s" % (max(0, int(r["start_time"] - now) // 60000), r.get("title") or "?"))
        if len(page) < 200:
            break
        offset += 200
except Exception as e:
    print("cannot read /api/recordings: " + type(e).__name__)
    sys.exit(2)
print("; ".join(busy))
sys.exit(1 if busy else 0)
PY
) || rc=$?
		case $rc in
		0) ;;
		1) GATE_MSG="recording active or starting within 60 min ($rec)"; return 1 ;;
		*) GATE_MSG="$rec"; return 1 ;;
		esac
		;;
	whitenoise-caster)
		local state
		state=$(printf '%s\n' "$(whitenoise_auth)" | curl -s -K - --max-time 10 http://127.0.0.1:8080/api/status 2>/dev/null |
			python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("state",""))' 2>/dev/null)
		if [ "$state" != disconnected ]; then
			GATE_MSG="cast state is '${state:-unknown}' (deploys only when disconnected)"
			return 1
		fi
		;;
	esac
	return 0
}

# --- one app -------------------------------------------------------------------------------
SUMMARY=() GATED=()
summary() { SUMMARY+=("$(printf '%-18s %s' "$1" "$2")"); log "$1: $2"; }

open_issue() { # id repo from to failing deploy_out logs_out rollback_note
	local id=$1 repo=$2 from=$3 to=$4 failing=$5 dout=$6 cout=$7 rnote=$8 dir=$9 body range
	if [ "$from" != unknown ]; then range="$(git -C "$dir" log --oneline --no-decorate -30 "$from..$to" 2>/dev/null | redact)"; else range="(deployed commit unknown)"; fi
	body=$(
		cat <<EOF
The weekly auto-deploy on the Pi deployed \`${to:0:7}\` and rolled it back because a check failed.

**Rollback:** $rnote

**Commits:** [\`${from:0:7}..${to:0:7}\`](https://github.com/$OWNER/$repo/compare/$from...$to)
\`\`\`
$range
\`\`\`

**Failing checks:**
$(sed 's/^/- /' <<<"$failing" | redact)

**Deploy output (tail):**
\`\`\`
$(tail -40 <<<"$dout" | redact)
\`\`\`

**Container log of the failed version (tail):**
\`\`\`
$(tail -60 <<<"$cout" | redact | cut -c1-300)
\`\`\`

Auto-deploy skips \`${to:0:7}\` from now on; the next commit on main is tried on the next run.
Run log on the Pi: \`$LOG\`.
EOF
	)
	case "$id" in familjen-ab | stal | springbud | tala | candor | recipes | betplan | vinted-assistant)
		body+=$'\n\nMigrations are not reversed by a rollback. If the deploy snapshotted the DB (deploy output above), restore it per the README if the schema changed.' ;;
	esac
	if gh issue create -R "$OWNER/$repo" --title "Auto-deploy rolled back" --body-file - <<<"$body" >"$STATE/.issue" 2>&1; then
		log "  issue: $(tail -1 "$STATE/.issue")"
	else
		log "  issue creation FAILED: $(tail -1 "$STATE/.issue" | redact)"
		printf '%s\n' "$body" >"$STATE/reports/unsent-issue-$id-$RUN_ID.md"
	fi
	rm -f "$STATE/.issue"
}

process_app() {
	local id repo dir c img tagre health cap
	IFS='|' read -r id repo dir c img tagre health cap <<<"$1"
	log "== $id"
	if [ ! -d "$dir/.git" ] && [ ! -f "$dir/.git" ]; then summary "$id" "skipped: no checkout at $dir"; return; fi
	if [ -n "$(git -C "$dir" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
		summary "$id" "skipped: checkout has local changes"; record "$id" skipped - - dirty; return
	fi
	if [ "$id" != streamvault ] && [ "$(git -C "$dir" branch --show-current)" != main ]; then
		summary "$id" "skipped: checkout is not on main"; record "$id" skipped - - not-main; return
	fi
	if ! git -C "$dir" fetch -q origin 2>/dev/null; then summary "$id" "skipped: git fetch failed"; return; fi
	local target head running target_cfg from=unknown ghcr="ghcr.io/$OWNER/$repo"
	target=$(git -C "$dir" rev-parse origin/main)
	head=$(git -C "$dir" rev-parse HEAD)
	running=$(container_image "$c")
	if [ -z "$running" ]; then summary "$id" "skipped: container $c not found"; record "$id" skipped - "$target" no-container; return; fi

	target_cfg=$(remote_config "$ghcr:sha-$target") || target_cfg=""
	if [ -n "$target_cfg" ] && [ "$target_cfg" = "$running" ]; then
		summary "$id" "up to date (${target:0:7})"; return
	fi
	# Which commit runs now? Walk back from origin/main to the newest commit whose image it is.
	local sha
	for sha in "$head" $(git -C "$dir" rev-list --max-count=15 "$target"); do
		[ "$(remote_config "$ghcr:sha-$sha" 2>/dev/null)" = "$running" ] && { from=$sha; break; }
	done
	if [ -z "$target_cfg" ]; then
		local ci newest=""
		ci=$(ci_state "$repo" "$target")
		for sha in $(git -C "$dir" rev-list --max-count=15 "$target"); do
			[ "$sha" = "$from" ] && break
			remote_config "$ghcr:sha-$sha" >/dev/null 2>&1 && { newest=$sha; break; }
		done
		if [ "$ci" = none ] && [ -z "$newest" ] && [ "$from" != unknown ]; then
			summary "$id" "up to date (${from:0:7}; newer commits have no image, e.g. docs-only)"; return
		fi
		summary "$id" "skipped: no image for origin/main ${target:0:7} (CI: $ci${newest:+; newest imaged commit ${newest:0:7} is not deployed})"
		record "$id" skipped "$from" "$target" "no-image ci=$ci"
		return
	fi
	if [ -f "$STATE/rolled-back/$id" ] && [ "$(cat "$STATE/rolled-back/$id")" = "$target" ]; then
		summary "$id" "skipped: ${target:0:7} was rolled back before; waiting for a newer commit"; return
	fi
	local ci
	ci=$(ci_state "$repo" "$target")
	if [ "$ci" != success ]; then
		summary "$id" "skipped: CI on ${target:0:7} is $ci"; record "$id" skipped "$from" "$target" "ci=$ci"; return
	fi
	if ! health_ok "$health"; then
		summary "$id" "skipped: unhealthy before deploy ($health)"; GATED+=("$id"); record "$id" skipped-gate "$from" "$target" unhealthy-before; return
	fi
	if ! gate "$id" "$c"; then
		summary "$id" "skipped by safety gate: $GATE_MSG"; GATED+=("$id"); record "$id" skipped-gate "$from" "$target" "$GATE_MSG"; return
	fi
	local commits
	commits=$([ "$from" = unknown ] && echo "?" || git -C "$dir" rev-list --count "$from..$target")
	if [ "$dry" = 1 ]; then
		summary "$id" "would deploy ${from:0:7} -> ${target:0:7} ($commits commits; CI success, image published, gates clear)"
		[ "$from" = unknown ] || git -C "$dir" log --oneline --no-decorate -10 "$from..$target" | sed 's/^/      /'
		return
	fi

	# --- deploy ---
	local start out rc tag
	start=$(date +%s)
	log "  deploying ${from:0:7} -> ${target:0:7} ($commits commits)"
	if [ "$id" = streamvault ]; then
		out=$(cd "$dir" && SOON_SECONDS=3600 WAIT_MINUTES=10 timeout --kill-after=60s "$cap" scripts/deploy-pi.sh --wait "$target" 2>&1)
	else
		out=$(cd "$dir" && timeout --kill-after=60s "$cap" ./scripts/deploy.sh --wait 2>&1)
	fi
	rc=$?
	sed 's/\x1b\[[0-9;]*m//g; s/^/    | /' <<<"$out" | redact
	local deployed now_img
	deployed=$(git -C "$dir" rev-parse HEAD)
	now_img=$(container_image "$c")
	tag=$(grep -oE -- '--rollback [^ ]+' <<<"$out" | tail -1 | awk '{print $2}')
	if [ -z "$tag" ]; then # fall back to the rollback tag that points at the pre-deploy image
		tag=$(docker image ls "$img" --format '{{.Tag}} {{.ID}}' | grep -E "^[^ ]+ " | while read -r t i; do
			[[ "$t" =~ $tagre ]] && [ "$(docker image inspect -f '{{.Id}}' "$img:$t")" = "$running" ] && echo "$t"
		done | sort -r | head -1)
	fi
	log "  deploy exit $rc; rollback tag: ${tag:-none}"

	if [ $rc != 0 ] && [ "$now_img" = "$running" ]; then
		if [ "$id" = streamvault ] && grep -q 'refusing to restart the server during a recording' <<<"$out"; then
			summary "$id" "skipped by safety gate: deploy-pi.sh saw a recording"; GATED+=("$id"); record "$id" skipped-gate "$from" "$target" recording; return
		fi
		summary "$id" "FAILED before switching (exit $rc); still on ${from:0:7}, nothing to roll back"
		record "$id" failed "$from" "$deployed" "deploy exit $rc, unchanged"
		return
	fi

	FAILS=()
	if [ $rc = 0 ]; then
		sleep 20
		log "  smoke checks"
		smoke "$id" "$c" "$start"
	else
		fail "deploy script exited $rc"
		logs_check "$c" "$start"
	fi
	if [ ${#FAILS[@]} = 0 ]; then
		summary "$id" "deployed ${from:0:7} -> ${deployed:0:7} (smoke ok; rollback tag ${tag:-none})"
		record "$id" deployed "$from" "$deployed" "rollback=${tag:-none}"
		return
	fi

	# --- rollback ---
	local failing=("${FAILS[@]}") clog rout rrc rnote
	clog=$(docker logs --since "$start" "$c" 2>&1 | tail -60)
	if [ -z "$tag" ]; then
		rnote="NOT rolled back: no rollback tag was found. Roll back by hand."
	else
		log "  rolling back to $img:$tag"
		if [ "$id" = streamvault ]; then
			rout=$(cd "$dir" && timeout --kill-after=60s "$cap" scripts/deploy-pi.sh --rollback "$tag" 2>&1)
			rrc=$?
			if [ $rrc != 0 ] && grep -q 'cannot check recordings' <<<"$rout"; then # API of the bad version is down
				rout=$(cd "$dir" && timeout --kill-after=60s "$cap" scripts/deploy-pi.sh --rollback "$tag" --force 2>&1)
				rrc=$?
			fi
		else
			rout=$(cd "$dir" && timeout --kill-after=60s "$cap" ./scripts/deploy.sh --rollback "$tag" 2>&1)
			rrc=$?
		fi
		sed 's/\x1b\[[0-9;]*m//g; s/^/    | /' <<<"$rout" | redact
		sleep 10
		if [ $rrc = 0 ] && health_ok "$health"; then
			rnote="rolled back to \`$img:$tag\` and the health check passes again."
		else
			rnote="rollback to \`$img:$tag\` exited $rrc and health is $(health_ok "$health" && echo OK || echo FAILING). **Needs attention.**"
		fi
	fi
	log "  $rnote"
	[ "$dry" = 1 ] || echo "$deployed" >"$STATE/rolled-back/$id"
	open_issue "$id" "$repo" "$from" "$deployed" "$(printf '%s\n' "${failing[@]}")" "$out" "$clog" "$rnote" "$dir"
	summary "$id" "ROLLED BACK ${deployed:0:7} (${failing[0]}); $rnote"
	record "$id" rolled-back "$from" "$deployed" "${failing[0]}"
}

# --- monthly report ------------------------------------------------------------------------
post_report() { # file
	local title
	title=$(head -1 "$1" | sed 's/^# //')
	if ! gh repo view "$REPORT_REPO" >/dev/null 2>&1; then
		log "report: $REPORT_REPO not reachable yet; kept $1 (posted by a later retry run)"
		return 1
	fi
	if gh issue create -R "$REPORT_REPO" --title "$title" --body-file <(tail -n +3 "$1") >"$STATE/.issue" 2>&1; then
		log "report: posted $(tail -1 "$STATE/.issue")"
		mv "$1" "${1%.md}.posted.md"
	else
		log "report: issue creation failed: $(tail -1 "$STATE/.issue" | redact)"
	fi
	rm -f "$STATE/.issue"
}

read -r -d '' PY_PRS <<'PY'
import json, sys
prs = [p for p in json.load(sys.stdin) if {l["name"].lower() for l in p["labels"]} & {"major", "security"}]
print("**Open major/security PRs:** " + ("none" if not prs else str(len(prs))))
for p in prs:
    labels = ", ".join(sorted(l["name"] for l in p["labels"] if l["name"].lower() in ("major", "security")))
    print("- [#%s](%s) %s (%s)" % (p["number"], p["url"], p["title"], labels))
PY
read -r -d '' PY_ALERTS <<'PY'
import json, sys
alerts = json.load(sys.stdin)
if not isinstance(alerts, list):
    print("**Open Dependabot alerts:** not available (" + str(alerts.get("message", "unknown error")).rstrip(".") + ")")
    sys.exit(0)
print("**Open Dependabot alerts:** " + (str(len(alerts)) if alerts else "none"))
for a in alerts[:20]:
    adv, pkg = a["security_advisory"], a["dependency"]["package"]
    print("- %s: `%s` (%s) %s [alert](%s)" % (adv["severity"], pkg["name"], pkg["ecosystem"], adv["ghsa_id"], a["html_url"]))
PY
read -r -d '' PY_DEPLOYS <<'PY'
import collections, sys
rows = [l.rstrip("\n").split("\t") for l in sys.stdin if l.strip()]
if not rows:
    print("No deploys, rollbacks or failures.")
    sys.exit(0)
count = collections.Counter((r[2], r[3]) for r in rows)
print("| App | Deployed | Rolled back | Failed |\n|---|---|---|---|")
for a in sorted({r[2] for r in rows}):
    print("| %s | %d | %d | %d |" % (a, count[(a, "deployed")], count[(a, "rolled-back")], count[(a, "failed")]))
print()
for r in rows:
    print("- %s %s %s `%s..%s` %s" % (r[0][:16].replace("T", " "), r[2], r[3], r[4][:7], r[5][:7], r[6]))
PY

report() {
	local month since file a repo
	month=$(date -d "$(date +%Y-%m-01) -1 day" +%Y-%m)
	since=$(date -d "$(date +%Y-%m-01) -1 month" -Iseconds)
	file="$STATE/reports/report-$month.md"
	{
		echo "# Monthly dependency and deploy report $month"
		echo
		echo "Generated on the Pi by \`auto-deploy report\` on $(date '+%F %R')."
		for a in "${APPS[@]}"; do
			IFS='|' read -r _ repo _ <<<"$a"
			echo
			echo "## $repo"
			gh pr list -R "$OWNER/$repo" --state open -L 100 --json number,title,url,labels 2>/dev/null |
				python3 -I -c "$PY_PRS" || echo "**Open major/security PRs:** could not list"
			echo
			{ gh api "repos/$OWNER/$repo/dependabot/alerts?state=open&per_page=100" 2>/dev/null || true; } |
				python3 -I -c "$PY_ALERTS" || echo "**Open Dependabot alerts:** not accessible (alerts disabled or no permission)"
		done
		echo
		echo "## Auto-deploys since $(date -d "$since" +%F)"
		if [ -s "$STATE/history.tsv" ]; then
			awk -F'\t' -v s="$since" '$1 >= s && ($4 == "deployed" || $4 == "rolled-back" || $4 == "failed")' "$STATE/history.tsv" |
				python3 -I -c "$PY_DEPLOYS"
		else
			echo "No auto-deploy history yet."
		fi
	} >"$file"
	if [ "$dry" = 1 ]; then cat "$file"; rm -f "$file"; return 0; fi
	log "report: wrote $file"
	post_report "$file"
}

# --- main ----------------------------------------------------------------------------------
exec 9>"$STATE/lock"
if ! flock -w 7200 9; then log "another auto-deploy run holds $STATE/lock for 2 h; giving up"; exit 1; fi
log "auto-deploy $mode run$([ "$dry" = 1 ] && echo ' (dry run)') starting; log $LOG"
preflight || { log "environment not usable; aborting"; exit 1; }
prune

if [ "$mode" = report ]; then report; exit $?; fi

targets=()
if [ "$mode" = retry ]; then
	for f in "$STATE"/reports/report-*.md; do
		[ -e "$f" ] && [[ "$f" != *.posted.md ]] && [ "$dry" = 0 ] && post_report "$f"
	done
	[ -s "$STATE/pending" ] && mapfile -t only <"$STATE/pending"
	if [ ${#only[@]} = 0 ]; then log "retry: nothing was skipped by a safety gate in the last run"; exit 0; fi
	log "retry: ${only[*]}"
fi
for a in "${APPS[@]}"; do
	if [ ${#only[@]} -gt 0 ]; then
		printf '%s\n' "${only[@]}" | grep -qx "${a%%|*}" || continue
	fi
	targets+=("$a")
done
[ ${#targets[@]} -gt 0 ] || { log "no matching apps (see --list)"; exit 2; }

if [ "$mode" = check ]; then
	for a in "${targets[@]}"; do
		IFS='|' read -r id _ _ c _ _ health _ <<<"$a"
		log "== $id"
		if gate "$id" "$c"; then g="gates clear"; else g="gate: $GATE_MSG"; fi
		if smoke "$id" "$c" "$(date -d '-10 min' +%s)"; then s="smoke ok"; else s="smoke FAILED (${#FAILS[@]})"; fi
		summary "$id" "$g; $s"
	done
else
	for a in "${targets[@]}"; do process_app "$a"; done
fi
[ "$dry" = 1 ] || printf '%s\n' "${GATED[@]}" | sed '/^$/d' >"$STATE/pending"

echo
echo "auto-deploy $mode summary ($(ts))$([ "$dry" = 1 ] && echo ', dry run'):"
printf '  %s\n' "${SUMMARY[@]}"
printf '%s\n' "${SUMMARY[@]}" | grep -qE 'ROLLED BACK|FAILED' && exit 1
exit 0
