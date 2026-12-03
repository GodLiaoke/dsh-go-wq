# dsh-go-wq

把 **dsh-go**（DeepSeek Harness 手机版）的 AI 工作能力接到 **WQ Files** 的 `worse_query` 沙箱逃逸上，让 Agent 能读写 iOS 上其他应用的数据容器。

- `wq-bridge/` — WQ Files 的一个新模块：**Local AI Bridge**（本地回环 HTTP API）
- `dsh-plugin/` — dsh-go 插件：注册 `wq_*` 工具，调用上面的桥
- `.github/workflows/build-ipa.yml` — 在 macOS runner 上编译打好补丁的 WQ Files IPA

---

## 为什么是"WQ 进程代理"而不是把漏洞代码搬进 dsh-go

`worse_query` 拿到的不是"一个全局权限"，而是**每个路径一个 sandbox extension**：

```
container_copy_sandbox_token()  →  token
sandbox_extension_consume(token) →  handle（只在本进程有效）
open()/read()/write() → 该路径这次被放行
```

`handle` 绑定在**签发它的进程**上，别的 App 即使拿到同一个 token 也无法使用（进程的 sandbox 状态不同）。所以整合只有一条正确链路：

```
dsh-go (AI)  ──HTTP/127.0.0.1──▶  WQ Files 进程  ──worse_query──▶  其他 App 的容器
```

WQ Files 已经是持有这些 extension 的进程，桥只是把它的 `wq_list / wq_read / wq_write / wq_sqlite` 变成 JSON API。Agent 侧不需要越狱、不需要注入、不需要复制漏洞代码，也不会因为 iOS 更新而单独失效——失效点仍然只有 WQ 自己的 `worse_query`。

## 组成

### 1. WQ Files：Local AI Bridge

`WQAIBridge.{h,m}`（新增），并在 `main.m` 加了一个设置入口、启动时自动拉起。

| 项 | 值 |
| --- | --- |
| 监听 | `127.0.0.1`，端口由系统分配（随机） |
| 认证 | `Authorization: Bearer <64 位 hex 令牌>`，常量时间比较 |
| 开关 | 默认关；Settings → AI Bridge |
| 写操作 | 默认关；再开 Allow Writes 才可写 |
| 生命周期 | App 进程内；关开关/杀进程即断 |

路由：

| 方法 | 路径 | 作用 |
| --- | --- | --- |
| GET | `/v1/health` | 状态、端口、是否可写、iOS 版本 |
| GET | `/v1/roots` | 容器根 + 每个 App/扩展的容器路径与 bundle id |
| GET | `/v1/list?path=&max=` | 列目录（worse_query 授权后） |
| GET | `/v1/stat?path=` | 存在性、大小、mtime、权限、可读性 |
| GET | `/v1/read?path=&offset=&length=` | 二进制分片 |
| GET | `/v1/read_text?path=&offset=&length=` | UTF-8 文本分片 |
| GET | `/v1/search?path=&q=&content=1&max=&depth=` | 文件名/内容搜索 |
| GET | `/v1/sqlite?path=&sql=&max=` | 只读 SQL 查询 |
| POST | `/v1/write?path=` | 覆盖写入（body 为原始字节） |
| POST | `/v1/create?path=&dir=1` | 建目录 / 建文件 |
| POST | `/v1/delete?path=&recursive=1&confirm=1` | 删除（递归需 confirm） |
| POST | `/v1/rename?path=&name=` | 同目录改名 |
| POST | `/v1/move?path=&dest=` | 移动到目录 |

写操作会拒绝：容器根与根之上的目录（`wq_is_protected_folder`）、备份存储（`wq_is_backup_storage_path`）。

### 2. dsh-go：`@godliaoke/dsh-wq-bridge` 插件

一个 DSH bundle（cordis 插件），`inject: ['tools', 'systemPrompt', 'sandboxPolicy']`，注册：

`wq_roots`、`wq_ls`、`wq_stat`、`wq_read`、`wq_find`、`wq_sqlite`、`wq_write`、`wq_mkdir`、`wq_delete`、`wq_move`

配置两项：

```json
{
  "endpoint": "http://127.0.0.1:53412",
  "token": "从 WQ Files 复制的令牌"
}
```

插件不缓存文件内容，每次调用就是一次 HTTP 请求；超时 60s（读写大文件 120s），由 `AbortSignal.timeout` 控制。

## 使用

1. 安装 WQ Files（见下方构建，或你自己签名的版本）。确认 iOS 26.0–26.7.2 / 27.0–27.3 beta 1。
2. WQ Files → Settings → **AI Bridge** → 打开 **Enable AI Bridge**；需要写入时再开 **Allow Writes**。
3. 复制 **Address** 与 **Token**（点击行即复制；第二行复制 `{"url":...,"token":...}`）。
4. 在 dsh-go 里安装插件 `@godliaoke/dsh-wq-bridge`（本地 bundle 或 npm），把上面两项填进插件配置。
5. 对话里让 Agent "看看微信的 Documents 目录"，它会先 `wq_roots` 找容器，再 `wq_ls`/`wq_read`。

命令行自测（Mac 或同设备终端内）：

```sh
curl -s -H "Authorization: Bearer $WQ_TOKEN" "http://127.0.0.1:$WQ_PORT/v1/health"
curl -s -H "Authorization: Bearer $WQ_TOKEN" "http://127.0.0.1:$WQ_PORT/v1/roots" | head -c 400
curl -s -H "Authorization: Bearer $WQ_TOKEN" \
  "http://127.0.0.1:$WQ_PORT/v1/list?path=/var/mobile/Containers/Data/Application"
```

## 安全边界

- 只绑回环；没有 Wi-Fi 暴露，不经过任何服务器。
- 令牌是唯一凭据：任何能读它的进程都能借 WQ 的权限。怀疑泄漏就 **Regenerate Token**（旧端口/旧令牌立即失效）。
- 写操作要单独开关；容器根、备份存储、系统目录在代码层拒绝。
- 桥不记录文件内容到任何位置；请求只存在于进程内。

## 构建 IPA

本地（macOS + Xcode 26）：

```sh
git clone https://github.com/GodLiaoke/WQFiles-redesign.git wq
cp wq-bridge/WQAIBridge.h wq-bridge/WQAIBridge.m wq/
cd wq && git apply ../wq-bridge/wq-files-ai-bridge.patch
WQ_SKIP_PREFLIGHT=1 WQFILES_FINAL_IPA="$PWD/WQFiles-AIBridge.ipa" bash build.sh
```

没有 Mac：推送到本仓库后运行 **Actions → build-ipa → Run workflow**，产物在 `WQFiles-AIBridge-ipa`。CI 用 `macos-26`（Xcode 26 / iOS 26 SDK），ad-hoc 签名，安装前需用 Sideloadly / 爱思 / TrollStore 之类自签（App Group 保持不变）。

dsh-go 的 IPA 是可选 job（`build_dsh`）：`flutter build ios --no-codesign`，产出未签名 IPA，再做自签。它不包含 WQ 的 ObjC 代码——插件跑在 dsh-go 的 JS 运行时里，通过回环访问 WQ 进程。

## 已验证 / 未验证

- 已验证：WQ 侧所有 API 都走 `WQAccess` 的真实函数（`wq_list/wq_read_range/wq_write/wq_create_dir/wq_delete/wq_delete_tree/wq_rename/wq_move/wq_stat/wq_open_for_reading`），签名与头文件一致；插件 `node --check` 通过。
- 未在本机验证：ObjC 编译与真机运行（本机是 Linux，无 Xcode/iOS SDK）。编译验证放在 CI 的 `wq-ipa` job；真机行为需要你在设备上测。

## 许可证

WQ Files 与 `WQAIBridge` 是 GPL-3.0-or-later（沿用上游 `worse_query` 的许可）。插件是 GPL-3.0-or-later。见 `LICENSE`。