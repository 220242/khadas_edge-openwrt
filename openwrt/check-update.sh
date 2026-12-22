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
##   newseries=26.03.0          a newer stable series, if there is one
##   result=uptodate
##        | wait (tagged, but not every image tool is on
##                downloads.openwrt.org yet: waiting=<targets>)
##        | ok (patches apply)
##        | fail (failed=<patch names>)
##   optional=<patch names>     patches-zt (own builds only) that do not
##                              apply: no reason to hold the release
##   kernel_old=6.12.112 kernel_new=6.12.122
## Exit status 0 unless the check itself could not run.

set -euo pipefail
cd "$(dirname "$0")/.."

OW_GIT=${OW_GIT:-https://github.com/openwrt/openwrt.git}
OW_MIRROR=${OW_MIRROR:-https://downloads.openwrt.org}
cur=$(cat openwrt/version)
series=${cur%.*}
series=${series%-rc*}

log() { echo "[i] $*" >&2; }
out() { echo "$1"; [ -z "${GITHUB_OUTPUT:-}" ] || echo "$1" >> "$GITHUB_OUTPUT"; }

retry() {
	local i
	for i in 1 2 3 4 5; do
		"$@" && return 0
		log "failed (try $i of 5): $*"
		sleep $((i * 10))
	done
	return 1
}

tags=$(retry git ls-remote --tags --refs "$OW_GIT" 'v[0-9]*' |
	sed -n 's#.*refs/tags/v##p' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V)
latest=${1:-$(echo "$tags" | grep -E "^${series/./\\.}\." | tail -n 1)}
[[ -z "$latest" || "$latest" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "[e] not a release: $latest" >&2; exit 1; }
[ -n "$latest" ] || { echo "[e] no release v$series.N in $OW_GIT" >&2; exit 1; }
out "current=$cur"
out "latest=$latest"
top=$(echo "$tags" | tail -n 1)
if [ "${top%.*}" != "$series" ] && [ "$(printf '%s\n%s\n' "$cur" "$top" | sort -V | tail -n 1)" = "$top" ]; then
	log "newer series: OpenWrt $top"
	out "newseries=$top"
fi

if [ "$latest" = "$cur" ] || [ "$(printf '%s\n%s\n' "$cur" "$latest" | sort -V | tail -n 1)" = "$cur" ]; then
	log "OpenWrt $cur is the newest release of $series"
	out "result=uptodate"
	exit 0
fi

# the tag comes days before the binaries: ImageBuilder of every target of
# ib/imagebuilder.sh, SDK of ib/sdk-feed.sh and ib/sdk-board.sh
waiting=
for t in $(sed -n 's#^[[:space:]]*T=\([a-z0-9]*\) S=\([a-z0-9]*\) .*#\1/\2#p' openwrt/ib/imagebuilder.sh | sort -u); do
	sums=$(curl -fsSL --retry 3 --max-time 60 \
		"$OW_MIRROR/releases/$latest/targets/$t/sha256sums" 2>/dev/null || true)
	need=imagebuilder
	case "$t" in x86/64|rockchip/armv8) need="imagebuilder sdk" ;; esac
	for k in $need; do
		grep -qE "[ *]openwrt-$k-[^ ]*\.tar\.(zst|xz)$" <<< "$sums" || waiting="$waiting $t:$k"
	done
done
if [ -n "$waiting" ]; then
	log "OpenWrt $latest is tagged, not on $OW_MIRROR yet:$waiting"
	out "waiting=${waiting# }"
	out "result=wait"
	exit 0
fi
log "OpenWrt $cur -> $latest: checking the patches"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
src=$tmp/openwrt
git init -q "$src"
retry git -C "$src" fetch -q --depth 1 "$OW_GIT" tag "v$latest"
git -C "$src" checkout -q "v$latest"

patchver=$(sed -n 's/^KERNEL_PATCHVER:=//p' "$src/target/linux/rockchip/Makefile")
kver() { sed -n "s/^LINUX_VERSION-$patchver = /$patchver/p"; }
out "kernel_new=$(kver < "$src/target/linux/generic/kernel-$patchver")"
out "kernel_old=$(curl -fsSL --retry 3 "https://raw.githubusercontent.com/openwrt/openwrt/v$cur/target/linux/generic/kernel-$patchver" 2>/dev/null | kver || true)"

failed='' optional=''
check() {	# check DIR PATCH, as apply_patch of openwrt/build.sh
	if git -C "$1" apply --check "$PWD/$2" 2>/dev/null; then
		log "OK   $2"
	elif git -C "$1" apply -C1 --check "$PWD/$2" 2>/dev/null; then
		log "OK   $2 (reduced context)"
	elif [[ "$2" = openwrt/patches-zt/* ]]; then
		log "FAIL $2 (optional)"
		optional="$optional ${2#openwrt/}"
	else
		log "FAIL $2"
		failed="$failed ${2#openwrt/}"
	fi
}

for p in openwrt/patches/*.patch openwrt/patches-kvm/*.patch; do
	[ -f "$p" ] || continue
	check "$src" "$p"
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
		retry git -C "$fdir" fetch -q --depth 1 "$url" "$commit"
		git -C "$fdir" checkout -q FETCH_HEAD
	fi
	for p in "$d"*.patch; do
		[ -f "$p" ] || continue
		check "$fdir" "${p#./}"
	done
done

[ -z "$optional" ] || out "optional=${optional# }"
if [ -n "$failed" ]; then
	out "result=fail"
	out "failed=${failed# }"
else
	out "result=ok"
fi
