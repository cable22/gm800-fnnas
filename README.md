# GM800 FnNAS 适配仓库

面向国美云平板 GM800（Rockchip RK3566）的飞牛 FnNAS 适配、固定上游、模块重编和离线镜像闸门。

本仓库参考 [cable22/s905l3a-armbian-codec](https://github.com/cable22/s905l3a-armbian-codec) 的工程方式：固定官方镜像和内核 commit，不追主分支；补丁与构建入口进入 Git；模块从正式镜像中的 headers 重编；镜像只做离线修改；产物只有通过分区、vermagic、depmod、文件回读、e2fsck/btrfs check 和 gzip 全量校验后才发布。

## 出包形态

公开交付物保留官方 FnNAS 的 p1/p2 布局：

- p1 `BOOT`：511 MiB，ext4
- p2 `ROOTFS`：6 GiB，Btrfs
- 官方系统保持未初始化状态，不包含机器账号、密码、容器、磁盘配置或个人数据
- GM800 只叠加最小硬件适配：DTB、匹配内核的模块、initramfs 修正和板级服务

裸 16 MiB head16 loader、私有 U-Boot、私钥、SSH host key 和 `authorized_keys` 不进入仓库、不进入公开镜像、不进入 Release。只有本机私有构建器可选择追加 head16，生成完整地址 `0x00000000` 的整盘 `.img.gz`。

## 固定上游

- 官方飞牛镜像：`ophub/fnnas` 的固定 Release asset
- 官方内核包：固定 40 位源码 commit 或固定版本与完整 SHA-256
- 官方母本和最终镜像不提交到 Git
- 固件、工具链、模块和镜像都用 SHA-256 固定
- 不用 `main`、`latest` 或浮动分支作为历史产物的构建基线

## 工作流

- `verify-patches`：校验补丁 SHA、补丁净应用和 shell/python 语法
- `track-ophub-release`：手动检查官方是否发新版本，生成追踪 Issue，不自动构建或发布
- `build-candidate`：手动给定官方 release、镜像资产和内核 commit，重编适配模块并离线组装候选镜像
- Release：只有人工勾选 `publish_release` 才创建；在真机验收前都视为测试版

## 本地构建

```bash
make check
make prepare
make build
```

本地构建要求 Ubuntu/Debian root 环境、loop 设备、`btrfs-progs`、`e2fsprogs`、`sgdisk`、`losetup`、`debugfs`、`depmod`、`mkimage` 和 `gzip`。脚本只修改镜像工作副本，不连接设备、不写分区、不刷机。

## 不发布

- `.img` / `.img.gz`
- 官方母本和根分区备份
- `loader_head16.img` / 任意 head16 产物
- 私钥、PEM key、SSH host key、`authorized_keys`
- GitHub token、密码、私有固件 URL 或签名文件

## 发布状态

构建成功不等于真机通过。正式状态必须另有冷启动、回退和硬件验收记录；否则只发布 Pre-release 或 Actions artifact。
