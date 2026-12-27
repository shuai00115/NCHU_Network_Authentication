# 构建 IPK

在仓库根目录运行 Node.js。打包脚本只读取 `package/`，不依赖 `router/`、`archive/` 或 `private/`；只复制 `package/` 到独立目录也能构建。

```sh
node package/build-ipk.js
```

输出位于 `package/dist/`。当前版本生成 `srun-core_0.2.1-2_all.ipk` 与 `luci-app-srun_0.2.1-2_all.ipk`。构建不连接路由器，生成的 IPK 由 Git 忽略。需要单独输出目录时可使用 `--out` 参数。

[打包脚本](../../package/build-ipk.js)直接遍历 `package/srun-core/files/` 整棵树，包括 [pppd-wrapper.sh](../../package/srun-core/files/usr/share/srun/pppd-wrapper.sh) 和 [collect-diag.sh](../../package/srun-core/files/usr/share/srun/collect-diag.sh)；它们随核心包安装为 `/usr/share/srun/`，与 OpenWrt SDK Makefile 一致。

构建后先运行[离线测试](testing.md)，再按[安装指南](../guides/installation.md)升级。通过 opkg 管理的安装不要混用直接复制脚本的部署方式。
