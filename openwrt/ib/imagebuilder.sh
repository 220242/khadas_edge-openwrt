#!/bin/bash
## Images with the official OpenWrt ImageBuilder: official kernel and kmods
## (apk add kmod-... works from downloads.openwrt.org), the packages of
## openwrt/ib/packages/*.list and the own feed packages (sdk-feed.sh).
## edge-v / edge-v-kvm: ImageBuilder of the source built kernel (HDMI, USB
## SSD root, KVM) from the kernel repository, packages of openwrt/diffconfig.
##
## USAGE
##   ./openwrt/ib/imagebuilder.sh VARIANT
##
##   edge-v          Khadas Edge-V, own kernel: HDMI console, root on USB SSD
##   edge-v-kvm      edge-v + KVM virtual machines (QEMU, luci-app-kvm)
##   x86-64-pc       PC / server x86_64 (UEFI + BIOS): Wi-Fi, 4G/5G, Docker, NICs
##   x86-64-vm       virtual machine x86_64: Proxmox / QEMU (qcow2), VMware
##                   (vmdk), VirtualBox (vdi), Hyper-V (vhdx), raw (img.gz)
##   i386-pc         32-bit PC, Pentium 4 and newer (BIOS)
##   edge-v-official Khadas Edge-V on the official rockchip kernel: HDMI
##                   console (own Rockchip DRM kmod, sdk-board.sh), root on
##                   a USB SSD / NVMe, official kmods
##   nanopi-r5c      FriendlyElec NanoPi R5C
##   nanopi-zero2    FriendlyElec NanoPi Zero2 (RK3528, device added here)
##   orangepi-zero2  Xunlong Orange Pi Zero2 (H616)
##   rpi-zero        Raspberry Pi Zero / Zero W
##   rpi-zero2       Raspberry Pi Zero 2 W
##
## ENV
##   OW_VER=             OpenWrt release (default: openwrt/version), SNAPSHOT:
##                       main branch (no edge-v / edge-v-kvm)
##   FEED_OUT=out/feed   own feed packages (.apk, from sdk-feed.sh)
##   OUT=out             images go to $OUT/VARIANT
##   WORK=build/ib       ImageBuilders / downloads

set -euo pipefail
. "$(dirname "$0")/common.sh"

VARIANT=${1:-}
FEED_OUT=${FEED_OUT:-$IB_ROOT/out/feed}
OUT=${OUT:-$IB_ROOT/out}
BOARD=
KERNEL=
SIZE=
LISTS=
HOST=openwrt
SSID=OpenWrt

case "$VARIANT" in
	edge-v|edge-v-kvm)
		T=rockchip S=armv8 PROFILE=khadas_edge-v KERNEL=$VARIANT
		HOST=khadas-edge SSID=Khadas-Edge ;;
	x86-64-pc)
		T=x86 S=64 PROFILE=generic SIZE=1024 HOST=openwrt-pc
		LISTS="base wificore wifipci wifiusb modem docker nic" ;;
	x86-64-vm)
		T=x86 S=64 PROFILE=generic SIZE=1024 HOST=openwrt-vm
		LISTS="base docker vm" ;;
	i386-pc)
		T=x86 S=generic PROFILE=generic SIZE=512 HOST=openwrt-i386
		LISTS="base wificore wifipci wifiusb modem nic" ;;
	edge-v-official)
		T=rockchip S=armv8 PROFILE=khadas_edge-v BOARD=khadas-edge-v SIZE=1024
		HOST=khadas-edge SSID=Khadas-Edge
		LISTS="base wificore wifipci wifiusb modem docker" ;;
	nanopi-r5c)
		T=rockchip S=armv8 PROFILE=friendlyarm_nanopi-r5c SIZE=1024 HOST=nanopi-r5c
		LISTS="base wificore wifipci wifiusb modem docker" ;;
	nanopi-zero2)
		T=rockchip S=armv8 PROFILE=friendlyarm_nanopi-zero2 BOARD=nanopi-zero2 SIZE=1024
		HOST=nanopi-zero2 LISTS="base wificore wifiusb docker" ;;
	orangepi-zero2)
		T=sunxi S=cortexa53 PROFILE=xunlong_orangepi-zero2 SIZE=1024 HOST=orangepi-zero2
		LISTS="base wificore wifiusb docker" ;;
	rpi-zero)
		T=bcm27xx S=bcm2708 PROFILE=rpi SIZE=512 HOST=rpi-zero
		LISTS="base wificore wifiusb" ;;
	rpi-zero2)
		T=bcm27xx S=bcm2710 PROFILE=rpi-3 SIZE=512 HOST=rpi-zero2
		LISTS="base wificore wifiusb" ;;
	*) sed -n 's/^## \{0,1\}//p' "$0" >&2; exit 1 ;;
esac

DEST=$OUT/$VARIANT
if [ -n "$KERNEL" ]; then
	IB=$WORK/imagebuilder-$VARIANT
	fetch_kernel_ib "$VARIANT" "$IB"
	# kmods / target packages / khadas feed of this kernel, the other feeds
	# from downloads.openwrt.org
	APK_REPO=$(kernel_apk_repo "$(cat "$IB/.khadas-kernel")")
	arch=$(sed -n 's/^CONFIG_TARGET_ARCH_PACKAGES="\(.*\)"$/\1/p' "$IB/.config")
	[ -n "$arch" ] || die "no CONFIG_TARGET_ARCH_PACKAGES in $IB/.config"
	{
		echo "$APK_REPO/targets/packages.adb"
		echo "$APK_REPO/khadas/packages.adb"
		for f in base packages luci routing telephony video; do
			echo "$OW_MIRROR/$OW_PATH/packages/$arch/$f/packages.adb"
		done
	} > "$IB/repositories"
	log "repositories: $(tr '\n' ' ' < "$IB/repositories")"
else
	IB=$WORK/imagebuilder-$T-$S
	fetch_tool imagebuilder "$T" "$S" "$IB"
fi

## own feed packages
# (kernel ImageBuilder: keep kernel / base-files / libc of its build)
[ -n "$KERNEL" ] || rm -rf "$IB/packages"
rm -f "$IB"/packages/packages.adb
mkdir -p "$IB/packages"
if ls "$FEED_OUT"/*.apk >/dev/null 2>&1; then
	cp "$FEED_OUT"/*.apk "$IB/packages/"
else
	die "no feed packages in $FEED_OUT (run openwrt/ib/sdk-feed.sh)"
fi

## a board OpenWrt does not have yet: device definition, profile, U-Boot,
## kernel (official Image + the board dtb as FIT) from boards/BOARD
inject_board() {
	local dir="$IB_ROOT/boards/$1"
	local DEVICE SOC LOADADDR VENDOR MODEL DTB UBOOT PACKAGES BOOTSCRIPT=
	. "$dir/board.conf"
	# EDGE_HDMI=0: no HDMI console package (sdk-board.sh did not build it)
	[ "${EDGE_HDMI:-1}" = 1 ] || PACKAGES=$(echo " $PACKAGES " | sed 's/ khadas-edge-console / /')
	local mk="$IB/target/linux/$T/image/$S.mk"
	local kdir kver tmp script=

	grep -q "^define Device/$DEVICE\$" "$mk" && return 0
	log "add device $DEVICE ($VENDOR $MODEL) from boards/$1"

	# own U-Boot boot script (kernel arguments), default: default.bootscript
	if [ -n "$BOOTSCRIPT" ]; then
		script=$1
		cp "$dir/$BOOTSCRIPT" "$IB/target/linux/$T/image/$script.bootscript"
	fi

	cat >> "$mk" <<-EOF

	define Device/$DEVICE
	  \$(Device/$SOC)
	  DEVICE_VENDOR := $VENDOR
	  DEVICE_MODEL := $MODEL
	  DEVICE_DTS := $(basename "$DTB" .dtb)
	  UBOOT_DEVICE_NAME := $UBOOT
	  BOOT_SCRIPT := $script
	  DEVICE_PACKAGES := $PACKAGES
	endef
	TARGET_DEVICES += $DEVICE
	EOF

	make -C "$IB" info >/dev/null	# generates .profiles.mk
	[ -f "$IB/.profiles.mk" ] || die "no .profiles.mk in $IB"
	cat >> "$IB/.profiles.mk" <<-EOF
	PROFILE_NAMES += DEVICE_$DEVICE
	DEVICE_${DEVICE}_NAME:=$VENDOR $MODEL
	DEVICE_${DEVICE}_HAS_IMAGE_METADATA:=1
	DEVICE_${DEVICE}_SUPPORTED_DEVICES:=${DEVICE/_/,}
	DEVICE_${DEVICE}_PACKAGES:=$PACKAGES
	EOF
	touch "$IB/.profiles.mk"

	# boot loader like binman's u-boot-rockchip.bin: idbloader at sector 64,
	# u-boot.itb at sector 16384 (the image recipe writes it at sector 64)
	local idir
	idir=$(ls -d "$IB"/staging_dir/target-*/image 2>/dev/null | head -n 1)
	[ -n "$idir" ] || idir=$(ls -d "$IB"/staging_dir/target-* | head -n 1)/image
	mkdir -p "$idir"
	tmp="$idir/$UBOOT-u-boot-rockchip.bin"
	dd if="$dir/u-boot/idbloader.img" of="$tmp" 2>/dev/null
	dd if="$dir/u-boot/u-boot.itb" of="$tmp" seek=$((16384 - 64)) conv=notrunc 2>/dev/null

	# kernel: FIT with the lzma compressed official Image + the board dtb,
	# as the rockchip image recipe builds it (kernel-bin | lzma | fit lzma)
	kdir=$(find "$IB/build_dir" -maxdepth 2 -type d -name "linux-${T}_${S}" | head -n 1)
	[ -d "$kdir" ] || die "no kernel directory in $IB/build_dir"
	kver=$(basename "$(ls -d "$kdir"/linux-[0-9]* | head -n 1)")
	kver=${kver#linux-}
	tmp=$WORK/kernel-$DEVICE
	rm -rf "$tmp"
	mkdir -p "$tmp"
	if [ -f "$kdir/Image" ]; then
		cp "$kdir/Image" "$tmp/kernel"
		"$IB/staging_dir/host/bin/lzma" e "$tmp/kernel" -lc1 -lp2 -pb2 "$tmp/kernel.lzma"
	else
		# no plain Image in this ImageBuilder: take the (lzma) kernel of
		# another device of the same SoC family
		local fit
		fit=$(ls "$kdir"/*-kernel.bin | head -n 1)
		log "no $kdir/Image, kernel from $(basename "$fit")"
		dumpimage -T flat_dt -p 0 -o "$tmp/kernel.lzma" "$fit"
	fi
	cp "$dir/$DTB" "$tmp/board.dtb"
	"$IB/scripts/mkits.sh" -D "$DEVICE" -o "$tmp/kernel.its" -k "$tmp/kernel.lzma" \
		-C lzma -d "$tmp/board.dtb" -a "$LOADADDR" -e "$LOADADDR" \
		-c config-1 -A arm64 -v "$kver"
	mkimage -f "$tmp/kernel.its" "$kdir/$DEVICE-kernel.bin" >/dev/null
	log "kernel $kver + $(basename "$DTB") -> $DEVICE-kernel.bin"
}
[ -n "$BOARD" ] && inject_board "$BOARD"

## packages available for this target: index.json of every repository
avail=$WORK/avail-$T-$S.txt
: > "$avail"
repos=$(grep -hoE 'https?://[^ "]+/packages\.adb' "$IB"/repositories* 2>/dev/null | sort -u || true)
for r in $repos; do
	curl -fsSL --retry 3 "${r%packages.adb}index.json" 2>/dev/null |
		python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin)["packages"]))' >> "$avail" || \
		log "no index.json for $r"
done
for f in "$IB"/packages/*.apk; do
	basename "$f" | sed -E 's/-[0-9][^-]*(-r[0-9]+)?\.apk$//'
done >> "$avail"
[ -s "$avail" ] || log "package index not readable, not checking optional packages"
have() { [ ! -s "$avail" ] || grep -qx "$1" "$avail"; }

## package list
pkgs=""
if [ -n "$KERNEL" ]; then
	cfgs="$IB_TOP/diffconfig"
	[ "$KERNEL" = edge-v-kvm ] && cfgs="$cfgs $IB_TOP/diffconfig-kvm"
	pkgs=$(cat $cfgs | sed -n -e 's/^CONFIG_PACKAGE_\(.*\)=y$/\1/p' \
		-e 's/^# CONFIG_PACKAGE_\(.*\) is not set$/-\1/p' | tr '\n' ' ')
fi
if [ "$KERNEL" = edge-v-kvm ]; then
	# downloads.openwrt.org follows the 25.12 branch: a newer official QEMU
	# (no edk2 on rockchip) would win over the own one, so pin its version
	# ("~", not "=": FormatPackages of the ImageBuilder gives a "=version" to
	# every package after it too)
	curl -fsSL --retry 5 --retry-all-errors "$APK_REPO/khadas/packages.adb" -o "$WORK/khadas.adb" ||
		die "can not read $APK_REPO/khadas/packages.adb"
	qver=$("$IB/staging_dir/host/bin/apk" adbdump --allow-untrusted "$WORK/khadas.adb" |
		grep -A 1 -E 'name: qemu-aarch64-softmmu$' | sed -n 's/.*version: *//p' | head -n 1)
	[ -n "$qver" ] || die "no qemu-aarch64-softmmu in $APK_REPO/khadas"
	log "QEMU $qver"
	pkgs=$(echo " $pkgs " | sed -E "s/ (qemu-[a-z0-9_-]+) / \\1~$qver /g; s/ (qemu-[a-z0-9_-]+) / \\1~$qver /g")
fi
for l in $LISTS; do
	while read -r p; do
		case "$p" in
			""|\#*) continue ;;
			-*) pkgs="$pkgs $p" ;;
			\?*)
				p=${p#\?}
				dep=${p#*:}
				p=${p%%:*}
				if have "$p" && { [ "$dep" = "$p" ] || have "$dep"; }; then
					pkgs="$pkgs $p"
				else
					log "optional package $p not available for $T/$S, skipped"
				fi
				;;
			*) pkgs="$pkgs $p" ;;
		esac
	done < "$IB_TOP/ib/packages/$l.list"
done

## first boot defaults: hostname / SSID, single network port = DHCP uplink,
## Docker firewall, stable MAC on added boards
FILES=$WORK/files-$VARIANT
rm -rf "$FILES"
mkdir -p "$FILES/etc/uci-defaults"
if [ -n "$KERNEL" ]; then
	# as the source build: every first boot script, the kmod repository
	cp -a "$IB_TOP/files/." "$FILES/"
	echo "$APK_REPO" > "$FILES/etc/khadas-apk-repo"
else
	cp "$IB_TOP/files/etc/uci-defaults/96-docker-firewall" \
	   "$IB_TOP/files/etc/uci-defaults/98-khadas-network" "$FILES/etc/uci-defaults/"
fi
[ -n "$BOARD" ] && cp "$IB_TOP/files-ib/etc/uci-defaults/93-mac-from-mmc" "$FILES/etc/uci-defaults/"
cat > "$FILES/etc/uci-defaults/90-board-name" <<EOF
#!/bin/sh
# host name (router list, http://$HOST.local/) and Wi-Fi SSID of this image
[ "\$(uci -q get system.@system[0].hostname)" = OpenWrt ] && {
	uci set system.@system[0].hostname='$HOST'
	uci commit system
}
[ -f /etc/config/wifiauto ] && [ "\$(uci -q get wifiauto.main.ssid)" = Khadas-Edge ] && {
	uci set wifiauto.main.ssid='$SSID'
	uci commit wifiauto
}
exit 0
EOF
chmod +x "$FILES/etc/uci-defaults/"*
# which release images fit this one (luci-app-khadas-fwupdate): a tag build
# is that release, any other build is newer than releases published before it
# snapshot images follow the rolling pre-release "snapshot" (snapshot.yml),
# named snapshot-<run id> after the run that built it
tag=
channel=stable
[ "${GITHUB_REF_TYPE:-}" = tag ] && tag=${GITHUB_REF_NAME:-}
if [ "$OW_VER" = SNAPSHOT ]; then
	channel=snapshot
	tag=${GITHUB_RUN_ID:+snapshot-$GITHUB_RUN_ID}
fi
cat > "$FILES/etc/khadas-release" <<EOF
VARIANT='$VARIANT'
REPO='${GITHUB_REPOSITORY:-220242/khadas_edge-openwrt}'
TAG='$tag'
CHANNEL='$channel'
BUILD_DATE='$(date -u +%Y-%m-%dT%H:%M:%SZ)'
COMMIT='${GITHUB_SHA:-}'
EOF

log "$VARIANT: $T/$S $PROFILE, packages:$pkgs"
BIN=$WORK/bin-$VARIANT
rm -rf "$BIN"
# downloads.openwrt.org sometimes cuts a package download ("ADB integrity
# error", "unexpected end of file"): apk then fails the whole image; the
# packages already fetched stay in the ImageBuilder cache, so retry
for try in 1 2 3; do
	make -C "$IB" image PROFILE="$PROFILE" PACKAGES="$pkgs" FILES="$FILES" \
		${SIZE:+ROOTFS_PARTSIZE="$SIZE"} BIN_DIR="$BIN" && break
	[ "$try" -lt 3 ] || die "make image failed 3 times"
	log "make image failed (try $try), retry in 30 s"
	rm -rf "$BIN"
	sleep 30
done

if [ "$KERNEL" = edge-v-kvm ]; then
	# the QEMU of the kernel repository (edk2 UEFI), not the official one
	root=$(ls -d "$IB"/build_dir/target-*/root-rockchip | head -n 1)
	[ -f "$root/usr/share/qemu/edk2-aarch64-code.fd" ] ||
		die "QEMU without edk2 UEFI firmware in the image (official qemu package?)"
fi

## canonical file names
rm -rf "$DEST"
mkdir -p "$DEST"
name=openwrt-$OW_VER-$VARIANT
pick() { ls "$BIN"/*"$1" 2>/dev/null | head -n 1 || true; }
[ -n "$KERNEL" ] || cp "$(ls "$BIN"/*.manifest | head -n 1)" "$DEST/$name.manifest"

case "$VARIANT" in
	edge-v|edge-v-kvm)
		# names of the source build: openwrt-<version>-rockchip-armv8-khadas_edge-v[-kvm]-...
		for f in "$BIN"/*khadas_edge-v*.img.gz "$BIN"/*khadas_edge-v*.manifest; do
			[ -f "$f" ] || continue
			b=$(basename "$f")
			b=${b/#openwrt-rockchip-/openwrt-$OW_VER-rockchip-}
			[ "$VARIANT" = edge-v-kvm ] && b=${b/khadas_edge-v/khadas_edge-v-kvm}
			cp "$f" "$DEST/$b"
		done
		;;
	x86-64-pc)
		cp "$(pick squashfs-combined-efi.img.gz)" "$DEST/$name-efi.img.gz"
		cp "$(pick squashfs-combined.img.gz)" "$DEST/$name-bios.img.gz"
		;;
	x86-64-vm)
		# GPT image with GRUB for UEFI (OVMF) and BIOS (SeaBIOS)
		efi=$(pick squashfs-combined-efi.img.gz)
		[ -n "$efi" ] || die "no image in $BIN"
		cp "$efi" "$DEST/$name.img.gz"
		raw=$WORK/$name.img
		gzip -dc "$efi" > "$raw" 2>/dev/null || true	# trailing metadata
		[ -s "$raw" ] || die "can not unpack $efi"
		qemu-img convert -f raw -O qcow2 -c "$raw" "$DEST/$name.qcow2"
		qemu-img convert -f raw -O vmdk "$raw" "$DEST/$name.vmdk"
		qemu-img convert -f raw -O vdi "$raw" "$DEST/$name.vdi"
		qemu-img convert -f raw -O vhdx -o subformat=dynamic "$raw" "$DEST/$name.vhdx"
		rm -f "$raw"
		;;
	i386-*)
		img=$(pick squashfs-combined.img.gz)
		[ -n "$img" ] || img=$(pick squashfs-combined-efi.img.gz)
		cp "$img" "$DEST/$name-bios.img.gz"
		;;
	*)
		# boards: factory (first install, if the target has one) + sysupgrade
		f=$(pick squashfs-factory.img.gz)
		[ -n "$f" ] && cp "$f" "$DEST/$name-factory.img.gz"
		f=$(pick squashfs-sysupgrade.img.gz)
		[ -n "$f" ] || f=$(pick squashfs-sdcard.img.gz)	# sunxi: SD image = sysupgrade
		[ -n "$f" ] || die "no sysupgrade image in $BIN"
		cp "$f" "$DEST/$name-sysupgrade.img.gz"
		;;
esac
[ "$(ls "$DEST"/*.img.gz "$DEST"/*.qcow2 2>/dev/null | wc -l)" -gt 0 ] || die "no image for $VARIANT"

(cd "$DEST" && sha256sum -- * > "sha256sums-$VARIANT")
log "DONE: $DEST"
ls -l "$DEST"
