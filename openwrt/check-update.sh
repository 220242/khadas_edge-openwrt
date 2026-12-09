#!/bin/bash
## Newer OpenWrt release of the series in openwrt/version (25.12 -> the
## newest v25.12.N tag), and do the own patches apply to it?
##
## USAGE
##   ./openwrt/check-update.sh            # newest release of the series
##   ./openwrt/check-update.sh 25.12.7    # this release
##
## Prints the result; in GitHub Actions also writes to $GITHUB_OUTPUT:
##   current=25.12.6 latest=25.12.7
##   result=uptodate | ok (patches apply) | fail (failed=<patch names>)
## Exit status 0 unless the check itself could not run.

set -euo pipefail
cd "$(dirname "$0")/.."

OW_GIT=${OW_GIT:-https://github.com/openwrt/openwrt.git}
cur=$(cat openwrt/version)
series=${cur%.*}
series=${series%-rc*}

log() { echo "[i] $*" >&2; }
out() { echo "$1"; [ -z "${GITHUB_OUTPUT:-}" ] || echo "$1" >> "$GITHUB_OUTPUT"; }

latest=${1:-$(git ls-remote --tags --refs "$OW_GIT" "v$series.*" |
	sed -n 's#.*refs/tags/v##p' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1)}
[ -n "$latest" ] || { echo "[e] no release v$series.N in $OW_GIT" >&2; exit 1; }
out "current=$cur"
out "latest=$latest"

if [ "$latest" = "$cur" ] || [ "$(printf '%s\n%s\n' "$cur" "$latest" | sort -V | tail -n 1)" = "$cur" ]; then
	log "OpenWrt $cur is the newest release of $series"
	out "result=uptodate"
	exit 0
fi
log "OpenWrt $cur -> $latest: checking the patches"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
src=$tmp/openwrt
git init -q "$src"
git -C "$src" fetch -q --depth 1 "$OW_GIT" tag "v$latest"
git -C "$src" checkout -q "v$latest"

failed=
check() {	# check DIR PATCH
	if git -C "$1" apply --check "$PWD/$2" 2>/dev/null; then
		log "OK   $2"
	else
		log "FAIL $2"
		failed="$failed ${2#openwrt/}"
	fi
}

for p in openwrt/patches/*.patch openwrt/patches-kvm/*.patch; do
	[ -f "$p" ] && check "$src" "$p"
done

# feed patches: against the feed commit the release pins (GitHub mirrors)
for d in openwrt/patches*/feeds/*/; do
	[ -d "$d" ] || continue
	feed=$(basename "$d")
	line=$(grep -E "^src-git $feed " "$src/feeds.conf.default" || true)
	[ -n "$line" ] || { log "FAIL feed $feed not in feeds.conf.default"; failed="$failed feeds/$feed"; continue; }
	url=${line#src-git $feed }
	commit=${url##*^}
	url=$(echo "${url%^*}" | sed -e 's#https://git.openwrt.org/feed/#https://github.com/openwrt/#' \
		-e 's#https://git.openwrt.org/project/#https://github.com/openwrt/#')
	fdir=$tmp/feed-$feed
	if [ ! -d "$fdir" ]; then
		git init -q "$fdir"
		git -C "$fdir" fetch -q --depth 1 "$url" "$commit"
		git -C "$fdir" checkout -q FETCH_HEAD
	fi
	for p in "$d"*.patch; do
		[ -f "$p" ] && check "$fdir" "${p#./}"
	done
done

if [ -n "$failed" ]; then
	out "result=fail"
	out "failed=${failed# }"
else
	out "result=ok"
fi
