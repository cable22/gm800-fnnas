# 上游基线

本仓库跟随：

- 镜像：`ophub/fnnas`，固定 Release tag 和基础镜像 SHA-256
- 内核源码：`ophub/linux-6.18.y`，构建必须填完整 40 位 commit，不使用漂移的 `main`
- 内核包：固定 `6.18.18-rockchip.tar.gz` 的 SHA-256
- 驱动参考：GM800 原厂 4.19 DTB、运行日志、已验证源码和本机模块产物

## 基线规则

- `release_tag` 是镜像资产定位，不等于内核源码 commit。
- 历史构建必须同时保存镜像 SHA-256、内核 commit、headers SHA-256、工具链版本和模块 SHA-256。
- 更新官方镜像后，先运行补丁检查；不兼容就修正最小 overlay，不回到整棵源码分叉。
- 新内核上的节点、模块、初始化和冷启动必须重新真机验收，不沿用旧结果。
- 裸 head16 loader、私钥、机器 `authorized_keys` 和用户态备份不进入上游或公开 Release。

## 当前固定基线

- 内核版本：`6.18.18-trim`
- 官方母本：`fnnas_rockchip_rock-3c_k6.18.18_2026.09.23.img.gz`
- 母本 SHA-256：`8b79096c718786941ca976196b443e5381e0cf7837fd24d5c4d13f9009802103`
- 展开镜像 SHA-256：`554f6670755d1720d8e0a1e9d83eccde943b4f542ac459a56acb8ad04fc85eb7`
- 完整源码 commit：构建候选时填入，不能留 `null` 发布正式镜像。
