#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 VIKINGYFY

. "$(dirname "$(realpath "$0")")/retry.sh"

bash "$(dirname "$(realpath "$0")")/restore_recs02_regulatory_clamp.sh" || exit 1

PKG_PATH="$GITHUB_WORKSPACE/$WRT_DIR/package/"

preload_nikki_geodata() {
	mkdir -p "$GITHUB_WORKSPACE/files/etc/nikki/run"

	retry_cmd 5 15 curl -fL "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat" -o "$GITHUB_WORKSPACE/files/etc/nikki/run/geoip.dat"
	retry_cmd 5 15 curl -fL "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat" -o "$GITHUB_WORKSPACE/files/etc/nikki/run/geosite.dat"
	retry_cmd 5 15 curl -fL "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb" -o "$GITHUB_WORKSPACE/files/etc/nikki/run/geoip.metadb"
	retry_cmd 5 15 curl -fL "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/GeoLite2-ASN.mmdb" -o "$GITHUB_WORKSPACE/files/etc/nikki/run/ASN.mmdb"

	cd "$PKG_PATH" && echo "nikki geodata has been preloaded into files/etc/nikki/run!"
}

ZASHBOARD_VERSION="v3.30.0"
ZASHBOARD_URL="https://github.com/Zephyruso/zashboard/releases/download/${ZASHBOARD_VERSION}/dist-cdn-fonts.zip"
ZASHBOARD_SHA256="eb701f407523740cd725d5e4e737af7965d4d812eb23fc34d065e0cd06b7366e"

preload_nikki_zashboard() {
	local ui_dir="$GITHUB_WORKSPACE/files/etc/nikki/run/ui"
	local tmp_dir zip_file actual_sha
	tmp_dir="$(mktemp -d)" || exit 1
	zip_file="$tmp_dir/zashboard-${ZASHBOARD_VERSION}.zip"

	if ! retry_cmd 5 15 curl -fL "$ZASHBOARD_URL" -o "$zip_file"; then
		echo "ERROR: failed to download Zashboard ${ZASHBOARD_VERSION} from $ZASHBOARD_URL" >&2
		rm -rf "$tmp_dir"
		exit 1
	fi

	actual_sha="$(sha256sum "$zip_file" | awk '{print $1}')"
	if [ "$actual_sha" != "$ZASHBOARD_SHA256" ]; then
		echo "ERROR: Zashboard ${ZASHBOARD_VERSION} SHA256 mismatch: expected $ZASHBOARD_SHA256, got $actual_sha" >&2
		rm -rf "$tmp_dir"
		exit 1
	fi

	rm -rf "$ui_dir"
	mkdir -p "$ui_dir"
	if ! python3 - "$zip_file" "$ui_dir" <<'PYZIP'
from pathlib import Path
import shutil
import sys
import tempfile
import zipfile

zip_path = Path(sys.argv[1])
dest_dir = Path(sys.argv[2]).resolve()

with tempfile.TemporaryDirectory() as extract_tmp:
    tmp_root = Path(extract_tmp).resolve()
    with zipfile.ZipFile(zip_path) as zf:
        for member in zf.infolist():
            target = (tmp_root / member.filename).resolve()
            if tmp_root != target and tmp_root not in target.parents:
                raise ValueError(f"unsafe zip member path: {member.filename}")
        zf.extractall(tmp_root)
    source_root = tmp_root / "dist" if (tmp_root / "dist" / "index.html").is_file() else tmp_root
    if not (source_root / "index.html").is_file():
        raise ValueError("Zashboard archive missing index.html")
    for item in source_root.iterdir():
        dest = dest_dir / item.name
        if item.is_dir():
            shutil.copytree(item, dest)
        else:
            shutil.copy2(item, dest)
PYZIP
	then
		echo "ERROR: failed to extract Zashboard ${ZASHBOARD_VERSION} into $ui_dir" >&2
		rm -rf "$tmp_dir"
		exit 1
	fi

	rm -rf "$tmp_dir"
	[ -f "$ui_dir/index.html" ] || {
		echo "ERROR: Zashboard index.html missing after extraction: $ui_dir/index.html" >&2
		exit 1
	}
	cd "$PKG_PATH" && echo "nikki zashboard ${ZASHBOARD_VERSION} has been preloaded into files/etc/nikki/run/ui!"
}

preload_nikki_geodata
preload_nikki_zashboard

# 修复 procd 源码镜像 404：优先使用 GitHub 镜像仓库。
PROCD_MAKEFILE="../package/system/procd/Makefile"
if [ -f "$PROCD_MAKEFILE" ]; then
	sed -i 's#^PKG_SOURCE_URL:=.*procd\.git$#PKG_SOURCE_URL:=https://github.com/openwrt/procd.git#g' "$PROCD_MAKEFILE"
	if grep -q '^PKG_SOURCE_URL:=https://github.com/openwrt/procd.git$' "$PROCD_MAKEFILE"; then
		cd "$PKG_PATH" && echo "procd source url has been switched to GitHub mirror!"
	else
		echo "WARNING: procd mirror sed did not match, original URL retained" >&2
	fi
fi

# 修复 gettext-full 0.24.1 host 编译失败：上游源码树用 gnulib stable-202501 重新
# bootstrap，其 string-desc.h 将 sd_new_addr 的非常量分支改为 rw_string_desc_t，
# 与 0.24.1 的 msgl-iconv.c 返回类型不兼容。对齐 immortalwrt 上游提交
# 0237b9a06b（"gettext-full: update to 0.24.2"，含 DEPENDS 构建顺序修正），
# 将 gettext-full 升级到 0.24.2。
GETTEXT_MAKEFILE="./libs/gettext-full/Makefile"
GETTEXT_OLD_HASH="6164ec7aa61653ac9cdfb41d5c2344563b21f707da1562712e48715f1d2052a6"
GETTEXT_NEW_HASH="fcc0187f597aef6bc5bc95c629db1126315beb196b20570eaec6a4941850f7c5"
# Reviewed full-source candidate already ships gettext 1.0. Keep its recipe intact.
GETTEXT_1_0_HASH="71132a3fb71e68245b8f2ac4e9e97137d3e5c02f415636eb508ae607bc01add7"
if [ -f "$GETTEXT_MAKEFILE" ]; then
	if grep -q '^PKG_VERSION:=1\.0$' "$GETTEXT_MAKEFILE" && \
		grep -q "^PKG_HASH:=$GETTEXT_1_0_HASH\$" "$GETTEXT_MAKEFILE"; then
		cd "$PKG_PATH" && echo "gettext-full is already at reviewed 1.0!"
	elif grep -q '^PKG_VERSION:=0\.24\.2$' "$GETTEXT_MAKEFILE" && \
		grep -q "^PKG_HASH:=$GETTEXT_NEW_HASH\$" "$GETTEXT_MAKEFILE"; then
		cd "$PKG_PATH" && echo "gettext-full is already at 0.24.2!"
	elif grep -q '^PKG_VERSION:=0\.24\.1$' "$GETTEXT_MAKEFILE" && \
		grep -q "^PKG_HASH:=$GETTEXT_OLD_HASH\$" "$GETTEXT_MAKEFILE"; then
		sed -i 's/^PKG_VERSION:=0\.24\.1$/PKG_VERSION:=0.24.2/' "$GETTEXT_MAKEFILE"
		sed -i "s/^PKG_HASH:=$GETTEXT_OLD_HASH\$/PKG_HASH:=$GETTEXT_NEW_HASH/" "$GETTEXT_MAKEFILE"
		sed -i 's|^  URL:=https://www.gnu.org/software/gettext/$|  URL:=https://www.gnu.org/software/gettext/\n  DEPENDS:=+libunistring +libxml2|' "$GETTEXT_MAKEFILE"
		grep -q '^PKG_VERSION:=0\.24\.2$' "$GETTEXT_MAKEFILE" && \
			grep -q "^PKG_HASH:=$GETTEXT_NEW_HASH\$" "$GETTEXT_MAKEFILE" && \
			grep -q '^  DEPENDS:=+libunistring +libxml2$' "$GETTEXT_MAKEFILE" || {
			echo "ERROR: failed to bump gettext-full to 0.24.2" >&2
			exit 1
		}
		cd "$PKG_PATH" && echo "gettext-full has been bumped to 0.24.2!"
	else
		echo "ERROR: gettext-full version/hash is not reviewed (0.24.1, 0.24.2, 1.0) — source pin may have drifted" >&2
		exit 1
	fi
fi

# 修复 gnulib stable-202501 缺少 rw_string_desc_t：gettext 0.24.2 的 msgl-iconv.h
# 引用该类型，但仅在 gnulib stable-202507 中定义。对齐 immortalwrt 上游提交
# 837f5eaae2（"tools: gnulib: update to branch stable-202507"）。
GNULIB_MAKEFILE="$PKG_PATH/../tools/gnulib/Makefile"
GNULIB_PATCH_DIR="$PKG_PATH/../tools/gnulib/patches"
GNULIB_OLD_DATE="2025-07-01"
GNULIB_NEW_DATE="2026-07-04"
GNULIB_OLD_VER="a3151d456d6919c9066b54dc6f680452168165cf"
GNULIB_NEW_VER="b22f5a3037712a3c957a03071ce0b219cef4d65b"
GNULIB_OLD_HASH="b695d96e915ecd6c4551436f417cb2c0879aef4ef6318721c8d5cc86cb44ba9d"
GNULIB_NEW_HASH="d1423a784794e3e08bd03b397544821ece257aa748566386bd97219d1edf98d5"
GNULIB_FTS_SHA="2a5915114fef178ef4b5d5ea9705c3447ca4a3dbfcd476162334b41d998ee6ad"
GNULIB_OBSOLETE_PATCHES="
640-mem-hash-map.patch
645-next-prime.patch
646-hashcode-string.patch
647-hashkey-string.patch
650-package-version.patch
651-package-version-simplify.patch
652-package-version-simplify-further.patch
653-package-version-warning.patch
660-version-stamp.patch
689-vc-mtime.patch
755-clean-temp-hashkey.patch
795-string-desc-rename-functions.patch
796-vc-mtime-less-read.patch
797-vc-mtime-add-api.patch
798-vc-mtime-add-api.patch
799-vc-mtime-old-git.patch
900-str_startswith-module.patch
901-str_endswith-module.patch
"
if [ -f "$GNULIB_MAKEFILE" ]; then
	if grep -q "^PKG_SOURCE_VERSION:=$GNULIB_NEW_VER" "$GNULIB_MAKEFILE"; then
		cd "$PKG_PATH" && echo "gnulib is already at stable-202507!"
	elif grep -q "^PKG_SOURCE_VERSION:=$GNULIB_OLD_VER" "$GNULIB_MAKEFILE" && \
		grep -q "^PKG_MIRROR_HASH:=$GNULIB_OLD_HASH\$" "$GNULIB_MAKEFILE"; then
		sed -i "s/^PKG_SOURCE_DATE:=$GNULIB_OLD_DATE\$/PKG_SOURCE_DATE:=$GNULIB_NEW_DATE/" "$GNULIB_MAKEFILE"
		sed -i "s/^PKG_SOURCE_VERSION:=$GNULIB_OLD_VER/PKG_SOURCE_VERSION:=$GNULIB_NEW_VER/" "$GNULIB_MAKEFILE"
		sed -i "s/^PKG_MIRROR_HASH:=$GNULIB_OLD_HASH\$/PKG_MIRROR_HASH:=$GNULIB_NEW_HASH/" "$GNULIB_MAKEFILE"
		for p in $GNULIB_OBSOLETE_PATCHES; do
			rm -f "$GNULIB_PATCH_DIR/$p"
		done
		retry_cmd 5 15 curl -fsSL \
			"https://raw.githubusercontent.com/immortalwrt/immortalwrt/837f5eaae2/tools/gnulib/patches/120-unmangle-darwin-fts-h.patch" \
			-o "$GNULIB_PATCH_DIR/120-unmangle-darwin-fts-h.patch" || {
			echo "ERROR: failed to download gnulib 120-unmangle-darwin-fts-h.patch" >&2
			exit 1
		}
		grep -q "^PKG_SOURCE_DATE:=$GNULIB_NEW_DATE\$" "$GNULIB_MAKEFILE" && \
			grep -q "^PKG_SOURCE_VERSION:=$GNULIB_NEW_VER" "$GNULIB_MAKEFILE" && \
			grep -q "^PKG_MIRROR_HASH:=$GNULIB_NEW_HASH\$" "$GNULIB_MAKEFILE" || {
			echo "ERROR: failed to bump gnulib to stable-202507" >&2
			exit 1
		}
		[ "$(sha256sum "$GNULIB_PATCH_DIR/120-unmangle-darwin-fts-h.patch" | cut -d' ' -f1)" = "$GNULIB_FTS_SHA" ] || {
			echo "ERROR: gnulib 120-unmangle-darwin-fts-h.patch checksum mismatch" >&2
			exit 1
		}
		retry_cmd 5 15 curl -fsSL \
			"https://raw.githubusercontent.com/immortalwrt/immortalwrt/a3830a1589/tools/gnulib/patches/400-c23-qualifier-generic.patch" \
			-o "$GNULIB_PATCH_DIR/400-c23-qualifier-generic.patch" || {
			echo "ERROR: failed to download gnulib 400-c23-qualifier-generic.patch" >&2
			exit 1
		}
		retry_cmd 5 15 curl -fsSL \
			"https://raw.githubusercontent.com/immortalwrt/immortalwrt/a3830a1589/tools/gnulib/patches/410-unmacro-fts-functions.patch" \
			-o "$GNULIB_PATCH_DIR/410-unmacro-fts-functions.patch" || {
			echo "ERROR: failed to download gnulib 410-unmacro-fts-functions.patch" >&2
			exit 1
		}
		retry_cmd 5 15 curl -fsSL \
			"https://raw.githubusercontent.com/immortalwrt/immortalwrt/a3830a1589/tools/gnulib/patches/450-attribute-specifier-order.patch" \
			-o "$GNULIB_PATCH_DIR/450-attribute-specifier-order.patch" || {
			echo "ERROR: failed to download gnulib 450-attribute-specifier-order.patch" >&2
			exit 1
		}
		[ "$(sha256sum "$GNULIB_PATCH_DIR/400-c23-qualifier-generic.patch" | cut -d' ' -f1)" = "b12622af14a5b59ddc2328c93bc3333b7a99ac02b0b7363a9cea8018f9e185bb" ] || {
			echo "ERROR: gnulib 400-c23-qualifier-generic.patch checksum mismatch" >&2
			exit 1
		}
		[ "$(sha256sum "$GNULIB_PATCH_DIR/410-unmacro-fts-functions.patch" | cut -d' ' -f1)" = "85876c5586a101480de469b1ba9eac1fe92e59e1f874ebc04a46b817819e3b3e" ] || {
			echo "ERROR: gnulib 410-unmacro-fts-functions.patch checksum mismatch" >&2
			exit 1
		}
		[ "$(sha256sum "$GNULIB_PATCH_DIR/450-attribute-specifier-order.patch" | cut -d' ' -f1)" = "30aac3d15d2cd0f68611e8e84207a2b1d45d62574cc4999a615c6e64c7cf6078" ] || {
			echo "ERROR: gnulib 450-attribute-specifier-order.patch checksum mismatch" >&2
			exit 1
		}
		for p in $GNULIB_OBSOLETE_PATCHES; do
			[ ! -e "$GNULIB_PATCH_DIR/$p" ] || {
				echo "ERROR: obsolete gnulib patch survived: $p" >&2
				exit 1
			}
		done
		cd "$PKG_PATH" && echo "gnulib has been bumped to stable-202507!"
	else
		echo "ERROR: gnulib Makefile matches neither $GNULIB_OLD_VER (expected) nor $GNULIB_NEW_VER — source pin may have drifted" >&2
		exit 1
	fi
fi

# 修复 sbwml/luci-app-mosdns 的 ES6+ 语法与 LuCI jsmin 的兼容问题。
MOSDNS_ROOT="./luci-app-mosdns"
if [ -d "$MOSDNS_ROOT" ]; then
	"$GITHUB_WORKSPACE/Scripts/patch_mosdns_jsmin_compat.sh" "$MOSDNS_ROOT"
	cd "$PKG_PATH" && echo "mosdns jsmin compatibility has been fixed!"
fi

#预置HomeProxy数据
HP_DIR=""
for d in "$PKG_PATH"/*homeproxy*; do
	[ -d "$d" ] && HP_DIR="$d" && break
done
if [ -n "$HP_DIR" ]; then
	echo " "

	HP_RULE="surge"
	HP_PATH="homeproxy/root/etc/homeproxy"

	rm -rf ./$HP_PATH/resources/*

	retry_cmd 5 15 git clone -q --depth=1 --single-branch --branch "release" "https://github.com/Loyalsoldier/surge-rules.git" ./$HP_RULE/ || {
		echo "ERROR: failed to clone surge-rules for homeproxy" >&2
		exit 1
	}
	cd ./$HP_RULE/ && RES_VER=$(git log -1 --pretty=format:'%s' | grep -o "[0-9]*")

	echo $RES_VER | tee china_ip4.ver china_ip6.ver china_list.ver gfw_list.ver
	awk -F, '/^IP-CIDR,/{print $2 > "china_ip4.txt"} /^IP-CIDR6,/{print $2 > "china_ip6.txt"}' cncidr.txt
	sed 's/^\.//g' direct.txt > china_list.txt ; sed 's/^\.//g' gfw.txt > gfw_list.txt
	mv -f ./{china_*,gfw_list}.{ver,txt} ../$HP_PATH/resources/

	cd .. && rm -rf ./$HP_RULE/

	cd $PKG_PATH && echo "homeproxy date has been updated!"
fi

#修改argon主题字体和颜色
if [ -d "$PKG_PATH/luci-theme-argon" ]; then
	echo " "

	sed -i "s/primary '.*'/primary '#31a1a1'/; s/'0.2'/'0.5'/; s/'none'/'bing'/; s/'600'/'normal'/" \
		"$PKG_PATH/luci-theme-argon/luci-app-argon-config/root/etc/config/argon"

	echo "theme-argon has been fixed!"
fi

#修改aurora菜单式样
if [ -d *"luci-app-aurora-config"* ]; then
	echo " "

	cd ./luci-app-aurora-config/

	find ./root/ -type f -name "*aurora" -exec sed -i "s/nav_submenu_type '.*'/nav_submenu_type 'boxed-dropdown'/g" {} +

	cd $PKG_PATH && echo "theme-aurora has been fixed!"
fi

#修改qca-nss-drv启动顺序
NSS_DRV="../feeds/nss_packages/qca-nss-drv/files/qca-nss-drv.init"
if [ -f "$NSS_DRV" ]; then
	echo " "

	sed -i 's/START=.*/START=85/g' $NSS_DRV

	cd $PKG_PATH && echo "qca-nss-drv has been fixed!"
fi

#修改qca-nss-pbuf启动顺序
NSS_PBUF="./kernel/mac80211/files/qca-nss-pbuf.init"
if [ -f "$NSS_PBUF" ]; then
	echo " "

	sed -i 's/START=.*/START=86/g' $NSS_PBUF

	cd $PKG_PATH && echo "qca-nss-pbuf has been fixed!"
fi

#修复Rust编译失败
FEEDS_PACKAGES="$PKG_PATH/../feeds/packages"
RUST_FILE="$(find "$FEEDS_PACKAGES" -maxdepth 3 -type f -wholename '*/rust/Makefile' -print -quit 2>/dev/null)"
if [ -f "$RUST_FILE" ]; then
	echo " "

	sed -i 's/ci-llvm=true/ci-llvm=false/g' "$RUST_FILE"

	if grep -q 'ci-llvm=false' "$RUST_FILE"; then
		echo "rust has been fixed!"
	else
		echo "WARNING: rust ci-llvm sed did not match" >&2
	fi
fi

#修复DiskMan编译失败
DM_FILE="./luci-app-diskman/applications/luci-app-diskman/Makefile"
if [ -f "$DM_FILE" ]; then
	echo " "

	sed -i '/ntfs-3g-utils /d' $DM_FILE

	cd $PKG_PATH && echo "diskman has been fixed!"
fi

#修复luci-app-netspeedtest相关问题
if [ -d *"luci-app-netspeedtest"* ]; then
	echo " "

	cd ./luci-app-netspeedtest/

	grep -q '^exit 0$' ./netspeedtest/files/99_netspeedtest.defaults || \
		sed -i '$a\exit 0' ./netspeedtest/files/99_netspeedtest.defaults
	sed -i 's/ca-certificates/ca-bundle/g' ./speedtest-cli/Makefile

	cd $PKG_PATH && echo "netspeedtest has been fixed!"
fi
