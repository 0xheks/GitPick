# 同一仓库切换 HTTPS 账号的 IDE 实测

2026 年 12 月 22 日，IntelliJ IDEA 2026.2.4 和 VS Code 1.151.1 分别按工作、个人、工作顺序提交并推送。在同一工作目录、同一 `origin/main` 上，六次成功推送的作者、提交者、HTTPS 用户名、令牌归属均与选定账号一致。切换时没有重启 IDE，也没有清除凭据缓存。

**IDEA 需要勾选 Settings → Version Control → Git → Use credential helper。** 本机原先未勾选，第一次提交成功，但推送报 `unable to get password from user`。勾选后重试同一提交成功。测试结束后已恢复原设置。VS Code 使用内置源代码管理，未登录 GitHub。

## 接收端记录

| 接收时间 UTC | IDE 与提交 | 提交 SHA 前缀 | 作者 | 提交者 | HTTPS 用户 | 令牌归属 |
|---|---|---|---|---|---|---|
| 07:42:06 | IDEA-work | `ae763bf87c9a` | work | work | work | work |
| 07:45:39 | IDEA-personal | `482c5669b2fb` | personal | personal | personal | personal |
| 07:48:06 | VSCode-work | `3514f40e8a31` | work | work | work | work |
| 07:48:42 | VSCode-personal | `90b39e1f15a5` | personal | personal | personal | personal |
| 07:49:43 | IDEA-work-return | `7234f7b307b2` | work | work | work | work |
| 07:50:08 | VSCode-work-return | `bbab4815c5d3` | work | work | work | work |

两份署名分别为 `work <work@example.invalid>` 和 `personal <personal@example.invalid>`。[脱敏事件日志](HTTPS-IDE-2026-12-22.jsonl)包含完整 SHA、推送前后的分支位置和提交邮箱。首条 `fixture baseline` 由测试脚本创建，用于验证链路，不计入六次 IDE 推送。

## 缺少工作令牌时会发生什么

1. 在 GitPick 中恢复常用账号 `work`，在 IDEA 提交 `7234f7b307b2`。07:49:13 UTC 临时移走工作令牌，保留可用的个人令牌。
2. 在 IDEA 点击 Push，随后在 VS Code 执行 Git: Push，推送同一条待发提交。两边均提示「GitPick 已停止 HTTPS 认证」。远端 `main` 保持在 `90b39e1f15a5`，没有收到个人账号代推的提交。
3. 07:49:38 UTC 恢复工作令牌。在 IDEA 重试，接收端确认令牌属于 `work`。随后 VS Code 也以 `work` 新建并推送了一条提交。

## 测试范围

- 两款 IDE 均使用 macOS 27.2.1 的 `/usr/bin/git` 2.54.0（Apple Git-157）。六次提交与推送都从 IDE 界面发起。首次绑定和首次切到个人账号用 GitPick 测试版 CLI，其余切换通过 GitPick 测试窗口的「恢复常用」和「仅切换当前账号」完成。
- 本机 `https://localhost:63465/team/app.git` 使用临时 TLS 证书和 Git HTTP 后端。测试仓库单独信任该证书。服务端根据两枚独立的随机令牌识别用户，单独记录 HTTPS 用户名，并从接收后的裸仓库读取作者与提交者。服务端日志记录实际到达的推送，失败提示来自 IDE 窗口。
- 隔离版 GitPick 使用项目中的切换逻辑和凭据助手，另设测试资料库、助手路径和文件形式的模拟凭据库。未访问真实托管平台、真实令牌或系统钥匙串。第三方插件、远程开发环境和主动覆盖 Git 认证的客户端未测。
- 每轮都在上一轮完成后再切换，并在提交和推送之间保持同一账号。切换账号不会改写已有提交。若提交后再换号，提交作者与推送登录人可以不同。

## 复现步骤

在项目根目录启动隔离服务，保持终端打开。

```sh
Tests/build-managed.sh
/usr/bin/python3 Tests/ide-https.py
```

1. 等待输出 `READY`，在另一个终端进入输出中的 `root` 目录，执行 `./qa build-ui` 并打开生成的 `GitPick-IDE-QA.app`。只在两款 IDE 中打开输出中的 `repo` 目录，确认远端指向本机。
2. 在测试窗口选择账号，按表中顺序逐条执行 `./qa prepare 提交标题`，例如 `./qa prepare IDEA-work`。脚本只修改 `identity.txt`，账号与标题不符时会拒绝。用对应 IDE 提交该文件，提交消息与标题完全一致，再推送。每次用 `./qa summary` 检查结果。
3. 复现第五条的异常场景时，在提交后、推送前运行 `./qa pause-work`。依次用两个 IDE 推送并检查 `./qa status`，应仍领先远端一条。执行 `./qa resume-work` 后重试。
4. 用 `./qa summary` 核对每次推送。关闭测试窗口并执行 `./qa stop`，等待服务退出，临时私钥和测试令牌会自动移除。按需保留 `events.jsonl`，随后可清理本次创建的临时目录。
