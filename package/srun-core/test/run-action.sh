#!/bin/sh
# =============================================================================
# run-action.sh -- 用「独立进程」跑一个动作脚本（apply/dial/hangup/relay/diag）
#
# 与 run.sh 里直接 source status.sh 不同：动作脚本在真机上就是一个独立进程，
# 而且部分 sh 实现在「子 shell + 重定向 + 后台子进程」组合下会出怪问题
# （Windows busybox 会堆损坏），所以这里一律起新进程，顺带更贴近真机。
#
# 用法：sh run-action.sh <脚本名> [参数...]
# =============================================================================

TESTDIR=$(cd "$(dirname "$0")" && pwd)
ACTDIR=$TESTDIR/../files/usr/libexec/srun

[ -f "$TESTDIR/mocks.sh" ] || { printf 'missing mocks.sh\n' >&2; exit 1; }
. "$TESTDIR/mocks.sh"

_name=${1:-}
[ -n "$_name" ] || { printf 'usage: run-action.sh <script> [args...]\n' >&2; exit 2; }
shift

[ -f "$ACTDIR/$_name" ] || { printf 'missing %s\n' "$ACTDIR/$_name" >&2; exit 1; }
. "$ACTDIR/$_name" "$@"
