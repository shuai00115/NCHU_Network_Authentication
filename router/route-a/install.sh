#!/bin/sh
# Install Route A pppd wrapper + 持久化自愈服务 (init.d/srun) on OpenWrt.
# 不修改 network 配置以外的任何东西；WAN 的 UCI 配置见 README。
#
#   sh install.sh          安装/升级 wrapper 与自愈服务
#   sh install.sh --no-auto  不把 network.wan.auto 设为 0

set -eu

DIR=$(cd "$(dirname "$0")" && pwd)
TOKEN=/etc/srun.token
SRUN_DIR=/etc/srun
WRAPPER_SRC="$SRUN_DIR/pppd-wrapper.sh"
SET_AUTO=1

[ "${1:-}" = "--no-auto" ] && SET_AUTO=0

if [ "$(id -u)" != "0" ]; then
	echo "run as root" >&2
	exit 1
fi

for f in pppd-wrapper.sh srun.init; do
	[ -f "$DIR/$f" ] || { echo "缺少 $DIR/$f" >&2; exit 1; }
done

# 从 /etc/srun/install.sh 重跑时，$DIR 就是 /etc/srun，文件已在那里
if [ "$DIR" != "$SRUN_DIR" ]; then
	[ -x /usr/sbin/pppd ] || { echo "/usr/sbin/pppd not found" >&2; exit 1; }
fi

# ---------- 1. 安装 wrapper（保留 .real 备份） ----------
if [ ! -e /usr/sbin/pppd.real ] && [ -f /usr/sbin/pppd ]; then
	cp -p /usr/sbin/pppd /usr/sbin/pppd.real
	echo "backed up pppd -> /usr/sbin/pppd.real"
elif [ ! -e /usr/sbin/pppd.real ]; then
	echo "WARNING: /usr/sbin/pppd 与 pppd.real 都不存在，ppp 包可能未安装" >&2
fi

# ---------- 2. 持久化副本：整套安装器都放 /etc，固件升级(keep settings)不丢 ----------
# /tmp 是 tmpfs，重启即失；/etc 在 overlay 上，且 sysupgrade 勾选保留配置时会留下。
# 因此把「wrapper 源 + init 脚本 + 安装器本身」全部固化到 /etc/srun/，
# 以后随时可以 sh /etc/srun/install.sh 重装。
mkdir -p "$SRUN_DIR"
cp "$DIR/pppd-wrapper.sh" "$WRAPPER_SRC"
cp "$DIR/srun.init"       "$SRUN_DIR/srun.init"
cp "$DIR/install.sh"      "$SRUN_DIR/install.sh"
chmod 755 "$WRAPPER_SRC" "$SRUN_DIR/srun.init" "$SRUN_DIR/install.sh"
echo "installed persistent copies:"
echo "  $WRAPPER_SRC"
echo "  $SRUN_DIR/srun.init"
echo "  $SRUN_DIR/install.sh"

cp "$WRAPPER_SRC" /usr/sbin/pppd
chmod 755 /usr/sbin/pppd
echo "installed wrapper: /usr/sbin/pppd"

# ---------- 3. 基础配置文件 ----------
[ -f /etc/srun.realm ]  || printf '%s\n' 'stu.nchu.edu.cn' > /etc/srun.realm
[ -f /etc/srun.offset ] || printf '%s\n' '411' > /etc/srun.offset

if [ ! -f "$TOKEN" ]; then
	echo "WARNING: $TOKEN 缺失，拨号前必须创建（16 位小写 hex）" >&2
else
	chmod 600 "$TOKEN"
fi

touch /etc/srun.enabled

# ---------- 4. 自愈 / 时间闸门服务 ----------
cp "$SRUN_DIR/srun.init" /etc/init.d/srun
chmod +x /etc/init.d/srun
/etc/init.d/srun enable
echo "installed and enabled: /etc/init.d/srun"

# ---------- 5. 交给 init 脚本控制拨号时机 ----------
if [ "$SET_AUTO" = "1" ]; then
	uci set network.wan.auto='0'
	uci commit network
	echo "network.wan.auto=0（由 /etc/init.d/srun 在对时完成后拨号）"
fi

# ---------- 6. 立即生效（不影响已建立的会话） ----------
/etc/init.d/srun restart 2>/dev/null || true

sync
echo
echo "=== 安装完成 ==="
echo "  运行中   : /usr/sbin/pppd (原版: /usr/sbin/pppd.real)"
echo "  持久化   : $SRUN_DIR/{pppd-wrapper.sh,srun.init,install.sh}"
echo "  自愈服务 : /etc/init.d/srun   (已 enable)"
echo "  token    : $TOKEN"
echo
echo "说明：/tmp 里的安装包可以删，重启后也不会丢；"
echo "      重装直接执行  sh $SRUN_DIR/install.sh"
echo
echo "检查：/etc/init.d/srun status"
echo "拨号：/etc/init.d/srun restart   （或手动 ifup wan）"
