# 测试入口

从项目根目录执行以下命令。前两项使用 Node.js 和 tar，Windows 环境还需要 BusyBox。

```sh
node package/srun-core/test/test-luci.js
node package/srun-core/test/test-ipk.js
```

第一项检查 LuCI 表单、密码处理和冲突提示。第二项在临时目录生成两个 IPK，并检查包内容与模拟安装流程。

在支持 mktemp 的 Linux Shell 中，可用以下命令创建独立目录运行完整回归。测试结束时脚本会清理工作目录，请勿指向已有数据。

```sh
WORK=$(mktemp -d) || exit 1
WORK="$WORK" sh package/srun-core/test/run.sh
```

Windows 运行方式和各套件范围见[测试说明](../../package/srun-core/test/README.md)。离线测试使用合成账号。涉及真实断线、重启和卸载的验收请另行安排，见[后续验证](roadmap.md)。
