# @godliaoke/dsh-wq-bridge

dsh-go 插件：注册 `wq_*` 工具，通过 WQ Files 的 Local AI Bridge 访问其他 iOS 应用的数据容器。

## 安装

```sh
npm install @godliaoke/dsh-wq-bridge
```

或在 dsh-go 插件市场按本地 bundle 安装。配置：

```json
{
  "endpoint": "http://127.0.0.1:53412",
  "token": "<WQ Files → Settings → AI Bridge 的令牌>",
  "maxListing": "500"
}
```

`endpoint` 与 `token` 都必须与 WQ Files 当前显示的一致；WQ Files 重启后端口会变（令牌不变），重开开关后重新复制地址即可。

## 工具

`wq_roots` `wq_ls` `wq_stat` `wq_read` `wq_find` `wq_sqlite` `wq_write` `wq_mkdir` `wq_delete` `wq_move`

写类工具需要 WQ Files 里打开 **Allow Writes**；容器根、备份存储、系统目录由桥拒绝。

## 开发

```sh
node --check src/index.js
```
