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

### 三分区布局包（P1 + P2 + P3 64G + 尾部留空）

构建时加 `--layout p1-p2-p3`（GitHub Actions `build-candidate` 的 `layout` 输入默认即 `p1-p2-p3`），产出 `fnnas_rockchip_gm800_k6.18.18-three-partition.tar.gz`：

- P1 `BOOT`：511 MiB ext4，UUID `1a704d6e-ab6d-4d1a-8642-6d94b0eacc49`
- P2 `ROOTFS`：精确 6 GiB Btrfs，UUID `3aa9d59d-ad0a-471b-9c85-d08f3236b7a6`（`armbianEnv.txt` 与 `fstab` 同步固定）
- P3 `primary`：固定 64 GiB（LBA `13664256..147881983`，GPT PARTUUID `358b16e4-3667-40e6-b332-5703bdd4adcb`）。**全新刷机只把 P3 签名清干净（wipefs + 首尾各清 16 MiB），保持未格式化，绝不预写 ext4 固定 UUID、绝不往 `/etc/fstab` 写 `/vol01` 挂载项**
- P3 之后约 **46 GiB 保持未分配**，留给后续安卓开发
- 启动链：包内不含 LBA 34..32767 的 head16/U-Boot，刷机脚本也**绝不写这段 loader 区**（前提是机器已装支持 eMMC `boot.scr` 扫描的 GM800 U-Boot）

> **为什么 P3 不能写进 fstab 挂到 `/vol01`（真机实测根因）**：
> 飞牛原生存储空间不走 `/etc/fstab`，而是在存储管理建池后生成 `md0 (linux_raid_member)` → LVM `trim_<vg>-0` → ext4/btrfs，登记到 PostgreSQL `trim.mount` 表，由开机服务 `trim_init.service` 挂载到 **`/vol1`**（`id=1` → `/vol%u`）。
> 如果 P3 预先做成固定 UUID `358b...` 的 ext4 并写 fstab 挂 `/vol01`：飞牛建池时会先卸载它、格成 md+LVM 后却不挂载新 LV，留下失效的 `vol01.mount` 死等旧 UUID `358b...`，导致建盘完成后存储空间不可用。
> 正确用法：全新刷完后在飞牛「存储管理」里对 P3 创建存储空间；若建完状态未挂载，在 root shell 执行 `systemctl restart trim_init.service`，即会挂到 `/vol1`。旧机器若残留 `/etc/fstab` 中 `358b16e4-... /vol01` 行，先备份删除该行并 `systemctl daemon-reload` 再重启 `trim_init.service`。

刷机方式（推荐在 U 盘系统里执行，支持流式刷包，不在设备硬盘解压 6.5G 镜像）：

方式一：流式直接刷 `.tar.gz`（设备根分区只需几十 KB 临时空间放 GPT 头尾和脚本）：

```bash
# 只单独解出几 KB 的脚本到任意目录（例如 /root 或 U 盘里），镜像数据全部从 tar.gz 流式读取
mkdir -p /root/3part-flash
tar -xzf fnnas_rockchip_gm800_k6.18.18-three-partition.tar.gz -C /root/3part-flash ./flash-three-partition.sh
bash /root/3part-flash/flash-three-partition.sh --archive /path/to/fnnas_rockchip_gm800_k6.18.18-three-partition.tar.gz
bash /root/3part-flash/flash-three-partition.sh --archive /path/to/fnnas_rockchip_gm800_k6.18.18-three-partition.tar.gz --write
```

方式二：设备盘上有足够空间时，整包解压后刷：

```bash
tar -xzf fnnas_rockchip_gm800_k6.18.18-three-partition.tar.gz -C /path/to/3part
bash /path/to/3part/flash-three-partition.sh
bash /path/to/3part/flash-three-partition.sh --write
```

脚本每次只写约 6.5 GiB 数据（P1+P2），不重写 100+ GiB 全盘；`--write` 会拒绝覆盖正在作为根分区运行的 eMMC（所以当前已经跑在 eMMC 上的系统要刷 eMMC 时，需先重启进 U 盘系统再刷）。刷完做精确 511MiB/6GiB 读回哈希校验，不自动重启，确认后重启即可。

### 系统升级（保留 P3 数据）

**不要直接在飞牛网页里点官方系统升级/OTA**：官方升级会把 `/boot/Image`、`uInitrd` 软链指到官方通用内核并替换模块，GM800 的屏幕、触摸、NPU 等会失效。正确升级路径是走本仓库 GitHub Actions 出新包：

1. 打开 `Actions -> build-candidate -> Run workflow`（`layout` 选 `p1-p2-p3`）。
   - 如果上游飞牛发布了新底包：在 `track-ophub-release` 工作流确认新版 `release_tag`、`base_asset`、`base_sha256`，填到 `build-candidate` 里即可自动出新版适配包。
   - 如果只是重新出当前锁定版本的包：`release_tag`、`base_asset`、`base_sha256`、`kernel_commit` 按 `sources.lock.json` 填即可。
2. 等 GitHub 跑完自动发布 Pre-release，下载 `.tar.gz` 刷机包（含 `.sha256` 可核对）。
3. 在 GM800 上从 U 盘系统启动，执行升级刷写（加 `--keep-p3`）：

```bash
bash flash-three-partition.sh --archive fnnas_rockchip_gm800_k6.18.18-three-partition.tar.gz --keep-p3
bash flash-three-partition.sh --archive fnnas_rockchip_gm800_k6.18.18-three-partition.tar.gz --keep-p3 --write
```

- `--keep-p3` 跳过对 P3 的 `wipefs`/清零，**P3（64G）里的数据和飞牛存储池（`md0`/LVM）字节原样保留**；只更新 GPT 头尾和 P1/P2 系统分区。P3 原生池开机由 `trim_init.service` 自动挂到 `/vol1`。
- 注意：P2 根分区会被替换为干净发行版状态（账号、系统设置在 P2 内，会被重置为新包默认；新内核/DTB/模块/boot.scr 随之一起更新）。刷完确认无误再重启。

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
