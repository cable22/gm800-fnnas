# GM800 适配 overlay

所有公开源码和板级配置都按 SHA-256 固定。

更新官方内核时：

1. 固定官方镜像中的 `kernel.release`、`Module.symvers` 和完整源码 commit。
2. 从镜像提取 headers，在该 headers 下重编匹配模块。
3. 只检查和更新 `source-overlay/` 中因上游变化而失配的文件。
4. 用 `sha256sum -c SHA256SUMS` 校验补丁及 overlay。
5. 离线镜像闸门通过后，真机冷启动验收，再决定是否发布正式版。

裸 head16、私钥、SSH host key 和机器授权 key 不属于此目录。
