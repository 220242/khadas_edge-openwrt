#!/bin/bash
## Automatic update and release, run by .github/workflows/update.yml (daily,
## by hand, and when a build of a release tag failed). Every run looks at the
## current state and does the next step, so a missed or failed run is no harm:
##
##   1. KERNELS_TOKEN still valid? (expires soon: notice)
##   2. new OpenWrt release (check-update.sh): patches apply -> set-version.sh,
##      commit to the branch
##   3. release of openwrt/version:
##      no tag             -> tag v<version>-1, start build.yml on it
##      build is running   -> wait
##      build failed       -> the branch has a newer commit (a fix): next tag
##                            v<version>-<n+1>; else run the failed jobs again:
##                            right away up to MAX_TRIES attempts, then once a
##                            day (daily run) up to MAX_TRIES + MAX_DAYS, so a
##                            mirror that is down for a day is no harm
##      release published  -> nothing to do
##
## What needs a human becomes an issue; with issues disabled in the repository
## this run fails instead (GitHub mails that).
##
## USAGE   ./openwrt/ci-update.sh [VERSION]
## ENV     GITHUB_REPOSITORY, GH_TOKEN (contents, actions, issues: write),
##         KERNELS_REPO, KERNELS_TOKEN, BRANCH=nokvm, MAX_TRIES=3, MAX_DAYS=5

set -euo pipefail
cd "$(dirname "$0")/.."

R=repos/${GITHUB_REPOSITORY:?}
BRANCH=${BRANCH:-nokvm}
MAX_TRIES=${MAX_TRIES:-3}
MAX_DAYS=${MAX_DAYS:-5}
KERNELS_REPO=${KERNELS_REPO:-220242/khadas-kernels}
WEB=https://github.com/$GITHUB_REPOSITORY
rc=0

log() { echo "[i] $*"; [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "- $*" >> "$GITHUB_STEP_SUMMARY"; }

# notice TITLE BODY: one open issue per title, else fail this run at the end
notice() {
	local title="$1" body="$2" n
	echo "::warning::$title"
	log "**$title**"$'\n\n'"$body"
	n=$(gh api "$R/issues?state=open&per_page=100" 2>/dev/null |
		T="$title" python3 -c 'import json,os,sys; print(sum(i["title"] == os.environ["T"] for i in json.load(sys.stdin)))' 2>/dev/null) || n=0
	[ "${n:-0}" = 0 ] || { log "open issue exists"; return 0; }
	gh api "$R/issues" -f title="$title" -f body="$body" --jq .html_url 2>/dev/null && return 0
	log "can not open an issue (Settings → General → Features → Issues is off?): this run fails instead"
	rc=1
}

## 1. token of the kernel repository
token_ok=0
check_token() {
	local hdr code exp left fix
	fix="New fine-grained token (repository \`$KERNELS_REPO\`, Contents: Read and write) into the secret \`KERNELS_TOKEN\`: $WEB/settings/secrets/actions"
	[ -n "${KERNELS_TOKEN:-}" ] || { notice "No KERNELS_TOKEN secret" "$fix"; return; }
	hdr=$(mktemp)
	code=$(curl -sS --retry 5 --max-time 60 -D "$hdr" -o "$hdr.json" -w '%{http_code}' \
		-H "Authorization: Bearer $KERNELS_TOKEN" "https://api.github.com/repos/$KERNELS_REPO" || true)
	if [ "$code" = 200 ] && python3 -c 'import json,sys; sys.exit(not json.load(open(sys.argv[1])).get("permissions", {}).get("push"))' "$hdr.json"; then
		token_ok=1
		exp=$(tr -d '\r' < "$hdr" | sed -n 's/^github-authentication-token-expiration: //Ip')
		if [ -n "$exp" ]; then
			left=$(( ($(date -d "$exp" +%s) - $(date +%s)) / 86400 ))
			log "KERNELS_TOKEN: valid, $left days left"
			# fails the run without issues: not every day
			case "$left" in 14|7|3|2|1|0) notice "KERNELS_TOKEN expires on ${exp%% *}" "$fix" ;; esac
		fi
	elif [ "$code" = 200 ] || [ "$code" = 401 ] || [ "$code" = 403 ] || [ "$code" = 404 ]; then
		notice "KERNELS_TOKEN does not work (HTTP $code)" "New OpenWrt releases are not built until then. $fix"
	else
		log "GitHub API: HTTP $code for $KERNELS_REPO, try again at the next run"
	fi
	rm -f "$hdr" "$hdr.json"
}

## 2. new OpenWrt release
update_version() {
	local o result latest failed optional newseries waiting k_old k_new
	o=$(mktemp)
	GITHUB_OUTPUT=$o ./openwrt/check-update.sh ${1:+"$1"}
	get() { sed -n "s/^$1=//p" "$o" | tail -n 1; }
	result=$(get result) latest=$(get latest) failed=$(get failed) optional=$(get optional)
	newseries=$(get newseries) waiting=$(get waiting) k_old=$(get kernel_old) k_new=$(get kernel_new)
	rm -f "$o"

	# another series changes the kernel and the settings: not automatic
	# (Tuesdays only: without issues this fails the run)
	if [ -n "$newseries" ] && [ "$(date +%u)" = 2 ]; then
		notice "New OpenWrt series: $newseries" "The automatic update stays in the series of \`openwrt/version\` ($(cat openwrt/version)). To switch: \`./openwrt/check-update.sh $newseries\`, fix the patches, \`./openwrt/set-version.sh $newseries\`, push."
	fi
	case "$result" in
		uptodate) log "OpenWrt $(cat openwrt/version) is the newest release" ;;
		wait) log "OpenWrt $latest is tagged, downloads.openwrt.org not complete yet: $waiting" ;;
		fail)
			notice "OpenWrt $latest: patches do not apply" "The build stays on $(cat openwrt/version). \`./openwrt/check-update.sh $latest\` fails for: $failed. Fix them and push to \`$BRANCH\`, the next run does the rest." ;;
		ok)
			[ -z "$optional" ] || log "optional patches that do not apply (own builds only): $optional"
			KERNELS=${k_new:+${k_old:+$k_old -> }$k_new} ./openwrt/set-version.sh "$latest"
			git commit -qam "OpenWrt $latest (automatic update, patches checked)"
			push_branch
			log "switched to OpenWrt $latest" ;;
	esac
}

# a PR merged meanwhile: rebase onto it, try again
push_branch() {
	local i
	for i in 1 2 3; do
		git push -q origin "HEAD:$BRANCH" && return 0
		[ "$i" -lt 3 ] || return 1
		log "push to $BRANCH rejected, rebasing (try $i of 3)"
		git pull -q --rebase origin "$BRANCH"
	done
}

## 3. release of the current version
start_build() {	# start_build TAG
	git tag "$1"
	git push -q origin "refs/tags/$1"
	dispatch "$1"
}
dispatch() {	# pushes with the workflow token start no workflow
	gh api "$R/actions/workflows/build.yml/dispatches" -f ref="$1" -f 'inputs[targets]=all'
	log "build of $1 started: $WEB/actions/workflows/build.yml"
}

release_current() {
	local v tag n run id status concl try
	v=$(cat openwrt/version)
	tag=$(gh api "$R/releases?per_page=100" --jq \
		"[.[] | select((.tag_name | startswith(\"v$v-\")) and (.draft | not) and (.assets | length > 0))][0].tag_name // \"\"")
	[ -z "$tag" ] || { log "OpenWrt $v is released: $WEB/releases/tag/$tag"; return; }

	tag=$(git tag -l "v$v-*" | grep -E -- '-[0-9]+$' | sort -V | tail -n 1 || true)
	[ -n "$tag" ] || { start_build "v$v-1"; return; }

	run=$(gh api "$R/actions/workflows/build.yml/runs?branch=$tag&per_page=1" --jq \
		'.workflow_runs[0] // empty | "\(.id) \(.status) \(.conclusion) \(.run_attempt)"')
	[ -n "$run" ] || { dispatch "$tag"; return; }
	read -r id status concl try <<< "$run"
	[ "$status" = completed ] || { log "build of $tag: $status, attempt $try: $WEB/actions/runs/$id"; return; }

	n=${tag##*-}
	if [ "$concl" != success ] && [ "$(git rev-parse "$tag^{commit}")" != "$(git rev-parse HEAD)" ]; then
		log "build of $tag: $concl, $BRANCH has newer commits"
		start_build "v$v-$((n + 1))"
	elif { [ "$concl" = failure ] || [ "$concl" = timed_out ]; } && [ "$try" -lt "$MAX_TRIES" ]; then
		gh api -X POST "$R/actions/runs/$id/rerun-failed-jobs" >/dev/null
		log "build of $tag: $concl, failed jobs started again (attempt $((try + 1)) of $MAX_TRIES)"
	elif [ "${GITHUB_EVENT_NAME:-}" = workflow_run ]; then
		# a daily attempt failed: the daily run decides (and reports) tomorrow
		log "build of $tag: $concl after $try attempts, next attempt with the daily run"
	else
		if { [ "$concl" = failure ] || [ "$concl" = timed_out ]; } && [ "$try" -lt "$((MAX_TRIES + MAX_DAYS))" ]; then
			gh api -X POST "$R/actions/runs/$id/rerun-failed-jobs" >/dev/null
			log "build of $tag: $concl, daily attempt $((try + 1)) of $((MAX_TRIES + MAX_DAYS)) started"
		fi
		notice "Release $tag is not published" "Build: $concl after $try attempt(s), $WEB/actions/runs/$id. The failed jobs run again once a day up to $((MAX_TRIES + MAX_DAYS)) attempts. If it is not a network problem, push a fix to \`$BRANCH\`: the next run tags \`v$v-$((n + 1))\` and builds it."
	fi
}

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

# GitHub disables the schedules of a repository without commits for 60 days
for w in update.yml snapshot.yml; do
	gh api -X PUT "$R/actions/workflows/$w/enable" >/dev/null || log "can not re-enable $w"
done

check_token
if [ "$token_ok" = 1 ]; then
	update_version "${1:-}"
	release_current
fi
exit "$rc"
