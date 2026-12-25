#!/bin/bash
# ===========================================================================
# OpenWrt 构建自定义钩子 (10-custom.sh)
#
# 由 .github/workflows/*.yml 里 "Compile OpenWrt" 步骤的 private_url 指向本文件：
#   https://raw.githubusercontent.com/<owner>/<repo>/main/10-custom.sh
# 上游 build.sh (secrets.script_url_general -> init2.cooluc.com/build.sh) 会执行：
#   curl -u openwrt:$git_password -sO "$private_url"     # 存成 10-custom.sh
#   [ -f 10-custom.sh ] && bash 10-custom.sh
#
# 执行时机：feeds update/install 与 00~05 patch 脚本之后、.config 生成及
#           make defconfig 之前；工作目录 = /builder/openwrt（源码根）。
#
# 设计原则：不 fork 上游 build.sh，也不改上游托管的 25-config-*.config，
#           只做「加法 + 剪枝」。以后上游升级脚本 / config / 插件版本时，
#           本文件一般无需改动，直接合并上游 workflow 即可。
#
# 变更内容：
#   1) 去除 PassWall / PassWall2 / HomeProxy
#   2) 把 Open-Box 依赖的内核模块与工具编进固件
#   3) 首次启动自动安装 Open-Box（主程序不进 squashfs，独立自升级）
# ===========================================================================
set -e
umask 022

echo "::group::Customize packages (remove passwall/homeproxy, add open-box)"

# ---------------------------------------------------------------------------
# 0. 先执行原有私有自定义脚本（保留 OTA api_url 等原有行为）
#    workflow 里把旧的 secrets.private_url 传成 legacy_private_url
# ---------------------------------------------------------------------------
if [ -n "${legacy_private_url:-}" ]; then
    legacy_pass="${legacy_password:-${git_password:-}}"
    if curl -u "openwrt:${legacy_pass}" -fsS "$legacy_private_url" -o ./legacy-10-custom.sh; then
        bash ./legacy-10-custom.sh
        rm -f ./legacy-10-custom.sh
    else
        echo "::warning::legacy 10-custom.sh 下载失败，已跳过"
    fi
fi

# ---------------------------------------------------------------------------
# 1. 去除 PassWall / PassWall2 / HomeProxy
# ---------------------------------------------------------------------------
# 三者来自 02-prepare_package.sh 克隆的 sbwml/openwrt_helloworld (v5)：
#   package/new/helloworld/luci-app-passwall{,2,-homeproxy}
# 同一个 feed 还提供 nikki / mihomo-meta / sing-box 等（25-config-common 里
# 有 CONFIG_PACKAGE_luci-app-nikki=y 和 CONFIG_PACKAGE_mihomo-meta=y），
# 所以保留 feed 本身，只剪掉这三个包目录。
#
# 上游 25-config-common / 25-config-std-common 里写死的
#   CONFIG_PACKAGE_luci-app-homeproxy=y
# 不需要修改：make defconfig 时该符号已不存在，会被自动丢弃。
# 这样上游以后改动 config 也不会和本 fork 产生冲突。
HELLO=package/new/helloworld
rm -rf "$HELLO/luci-app-passwall" "$HELLO/luci-app-passwall2" "$HELLO/luci-app-homeproxy"

# 兜底：上游若把包挪到 feeds 或其它目录，连同 feeds install 生成的软链一起清掉
find package feeds -maxdepth 6 \( -type d -o -type l \) \
     \( -name luci-app-passwall -o -name luci-app-passwall2 -o -name luci-app-homeproxy \) \
     -prune -print 2>/dev/null | while IFS= read -r dir; do rm -rf "$dir"; done

# ---------------------------------------------------------------------------
# 以下 Open-Box 集成只对正式版 / 标准版生效：
# build-minimal.yml 与 build-snapshots.yml 带 MINIMAL_BUILD=y（无内置插件），
# build-core 带 OPENWRT_CORE=y（只编内核模块），都要保持原样。
# MINIMAL_BUILD / OPENWRT_CORE 由 workflow 的 export 传入，子进程可继承。
# ---------------------------------------------------------------------------
if [ "${MINIMAL_BUILD:-}" != "y" ] && [ "${OPENWRT_CORE:-}" != "y" ]; then

# ---------------------------------------------------------------------------
# 2. 把 Open-Box 所需的系统依赖编进固件
# ---------------------------------------------------------------------------
# Open-Box 不是 OpenWrt 软件包（仓库里没有 luci-app-open-box 的 Makefile），
# 官方通过 install.sh 把静态面板 + sing-box 内核 + GeoSite/GeoIP 装到
# /opt/open-box，并自带「检查更新 / update.sh」自升级通道。
# 因此固件只需保证内核模块与基础工具齐全，主程序交给首次启动联网安装，
# 固件 OTA 与 Open-Box 升级互不干扰。
#
# 用一个 DEFAULT:=y 的隐藏哑包把依赖 select 进来：
# OpenWrt 的 scripts/package-metadata.pl 会把 DEFAULT 生成 config 的
# "default y"，DEPENDS 里的 +pkg 生成 select，make defconfig 时自动带上。
# 这比修改上游托管的 25-config-common 更抗上游变更。
mkdir -p package/new/openbox-deps
cat > package/new/openbox-deps/Makefile <<'OPENBOX_DEPS_MAKEFILE'
include $(TOPDIR)/rules.mk

PKG_NAME:=openbox-deps
PKG_VERSION:=1
PKG_RELEASE:=1

include $(INCLUDE_DIR)/package.mk

define Package/openbox-deps
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=Open-Box first-boot prerequisites
  HIDDEN:=1
  DEFAULT:=y
  DEPENDS:=+kmod-tun +kmod-nft-queue +kmod-nft-nat +kmod-veth +ip-full +ca-bundle
endef

define Build/Prepare
endef

define Build/Compile
endef

define Package/openbox-deps/install
	true
endef

$(eval $(call BuildPackage,openbox-deps))
OPENBOX_DEPS_MAKEFILE

# ---------------------------------------------------------------------------
# 3. 首次启动自动安装 Open-Box（uci-defaults / 自定义 files）
# ---------------------------------------------------------------------------
# 上游 00-prepare_base.sh 已经在用 files/ 放自定义文件，
# include/image.mk 的 prepare_rootfs 会把 $(TOPDIR)/files 拷进 rootfs。
mkdir -p files/etc/uci-defaults
cat > files/etc/uci-defaults/99-open-box <<'OPENBOX_UCI_DEFAULTS'
#!/bin/sh
# Open-Box 首次启动自动安装。
# - 先检查安装标记，装过就直接成功退出（sysupgrade 后 /rom 里这份脚本会再跑一次）
# - 主程序位于 /opt/open-box（overlay），固件 OTA「保留配置」不会丢
# - 后续升级走面板「检查更新」或 update.sh，与本固件完全解耦
# - 失败时 exit 1：OpenWrt 会保留 uci-defaults 脚本，下次启动重试
[ -x /opt/open-box/openwrt/bin/open-box ] && exit 0

URL="https://raw.githubusercontent.com/liandu2024/Open-Box/main/scripts/install.sh"
PORT="${OPENBOX_PORT:-3036}"

for p in "" "https://ghfast.top/" "https://gh-proxy.com/" "https://gh.llkk.cc/"; do
    if command -v curl >/dev/null 2>&1; then
        s=$(curl -fsSL --connect-timeout 8 --max-time 30 "${p}${URL}" 2>/dev/null) || continue
    else
        s=$(wget -qO- --timeout=30 "${p}${URL}" 2>/dev/null) || continue
    fi
    case "$s" in "#!/bin/sh"*) ;; *) continue ;; esac
    printf '%s\n' "$s" | sh -s -- --port "$PORT"
    [ -x /opt/open-box/openwrt/bin/open-box ] && {
        logger -t open-box "installed successfully"
        exit 0
    }
done

logger -t open-box "install failed, will retry on next boot"
exit 1
OPENBOX_UCI_DEFAULTS
chmod 0644 files/etc/uci-defaults/99-open-box   # uci-defaults 脚本不应带可执行位

fi

# ---------------------------------------------------------------------------
# 4. 在线升级 (luci-app-ota) 的 API 地址
# ---------------------------------------------------------------------------
# 上游 build.sh 会生成 openwrt/ota/fw.json 并把它传到 dev.cooluc.com 的 FTP，
# /etc/config/ota 的 api_url 则由原有私有脚本设置。本 fork 没有这些 secrets，
# 所以改为：固件内 api_url 指向本仓库 raw 上的清单；workflow 在构建结束后
# 用本次产物（GitHub Release asset URL + sha256 + BUILD_DATE）重写该清单。
# ota_api_url 由 workflow 传入，缺省时兜底到本仓库 main 分支。
OTA_API="${ota_api_url:-https://raw.githubusercontent.com/zijingshan/openwrt/main/ota/x86_64.json}"
mkdir -p files/etc/uci-defaults
cat > files/etc/uci-defaults/98-ota-api <<'OTA_UCI_DEFAULTS'
#!/bin/sh
# sysupgrade 保留配置后，/rom 里的这份脚本会再次把 API 校正到本 fork 的清单
[ -f /etc/config/ota ] || exit 0
uci -q set ota.config.api_url='__OTA_API__'
uci -q commit ota
exit 0
OTA_UCI_DEFAULTS
sed -i "s|__OTA_API__|${OTA_API}|" files/etc/uci-defaults/98-ota-api
chmod 0644 files/etc/uci-defaults/98-ota-api

echo "::endgroup::"
