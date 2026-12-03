# WQ Files — Local AI Bridge

把这几个文件放进 WQ Files 源码根目录，应用补丁，然后按上游 `build.sh` 构建。

```sh
cp WQAIBridge.h WQAIBridge.m <wq-src>/
cd <wq-src>
git apply /path/to/wq-files-ai-bridge.patch   # build.sh + main.m
WQ_SKIP_PREFLIGHT=1 bash build.sh
```

补丁只做三件事：把 `WQAIBridge.m` 加进 clang 源列表、在 App 启动时 `wq_ai_bridge_autostart()`、在 Settings → Tools 加一行 **AI Bridge**。

API 与安全边界见仓库根 README。
