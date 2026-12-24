# GitPick

![platform](https://img.shields.io/badge/platform-macOS%2014%2B-lightgrey)
![swift](https://img.shields.io/badge/Swift-5-orange)
![license](https://img.shields.io/badge/license-MIT-blue)

**在 macOS 上管理多个 Git 账号。** 为每个仓库指定常用账号，也可以在同一个仓库、同一个平台上随时换号。GitPick 同时切换提交署名和推送身份，设置保存在仓库自己的 Git 配置里。退出工具后，照常在 IDE 或终端提交、推送即可。

> GitPick is a native macOS app for people who use several Git identities on one machine. It switches the commit author together with the push identity (SSH key or HTTPS token) per repository, and never touches your global Git configuration. The interface and the documentation are in Chinese.

## 为什么需要它

一台电脑上同时有公司账号和个人账号时，只改 `user.email` 换不掉推送身份。SSH 用哪把私钥、HTTPS 用哪个令牌，才决定远端认到的是谁。GitPick 把署名和登录作为一个账号一起切换，并在每次写入前后核对实际生效的配置。

## 功能

- **按仓库管理账号**：每个仓库一个常用账号，可以临时换号、恢复常用、撤销上次切换。
- **署名与登录一起切换**：提交姓名和邮箱，加上 SSH 私钥或 HTTPS 登录身份。
- **SSH 隔离**：同一主机上的多个账号各用各的私钥，只作用于当前主机和端口，兼容 SSH 别名和跳板机。
- **HTTPS 托管认证**：令牌只保存在 macOS 钥匙串，由仓库专用的凭据助手按推送地址提供。认证失败时停止，不回退到其他账号。
- **多平台**：GitHub、GitLab、Gitee，以及使用自定义域名、IP 和端口的自建服务。
- **整理多个仓库**：扫描目录、分组、匹配规则，批量预览后再应用。
- **可恢复**：每个仓库保留最近 30 次切换记录和接管前的恢复点。
- **JetBrains IDE 设置**：检测已安装的 IDE，用一个开关控制它的 Use credential helper。
- **菜单栏与命令行**：菜单栏快速切换，终端里用 `gitpick status`、`gitpick use` 等命令。
- **原生、无第三方依赖**：使用 SwiftUI 编写，只依赖系统自带的 Git 和 OpenSSH。

## 它不会做什么

GitPick 不创建提交，不执行推送，不修改远程地址，也不更改全局 Git 配置。所有改动只写入所选仓库的本地配置。写入前重读，写入后验证，验证失败时恢复原配置。

## 系统要求

- macOS 14 或更高版本
- Apple 芯片。发布包只提供 arm64 版本。构建脚本按当前架构编译，Intel 机型未经验证
- Xcode Command Line Tools，提供 `/usr/bin/git`，从源码构建时还提供 `swiftc`
- 使用 HTTPS 托管时，系统 Git 需要支持 `http.proactiveAuth` 和 `credential.interactive`

## 安装

1. 从 [Releases](https://github.com/0xheks/GitPick/releases/latest) 下载 `GitPick-<版本>-macOS-arm64.zip` 并解压。
2. **先把 `GitPick.app` 拖到「应用程序」文件夹，再打开。** 直接在下载目录打开时，macOS 可能从临时位置运行应用，仓库里记录的凭据助手路径之后会失效。
3. 应用使用本地临时签名，没有经过 Apple 公证，首次打开会被拦截。确认下载来源后，到「系统设置 → 隐私与安全性」点「仍要打开」。

如果之后系统仍拦截应用内的 `gitpick` 或 `git-credential-gitpick`，可以移除下载隔离标记：

```sh
xattr -dr com.apple.quarantine /Applications/GitPick.app
```

发布页附有 SHA-256 校验值，可以用 `shasum -a 256 <文件>` 核对。不希望运行未公证的应用时，请从源码构建。

## 从源码构建

```sh
git clone https://github.com/0xheks/GitPick.git
cd GitPick
./build.sh
open GitPick.app
```

`build.sh` 在项目目录生成 `GitPick.app`，其中包含命令行工具和凭据助手，使用本地临时签名。两点需要注意：

- 应用后的仓库会记录凭据助手的路径。请把应用包留在原位置，移动之后需要对托管仓库重新应用账号。
- 重新构建会改变助手的签名，钥匙串可能要求再次授权访问已保存的令牌。

## 快速开始

1. 打开 `GitPick.app`，添加或拖入本地 Git 仓库。也可以用「扫描目录」一次登记多个。登记不会修改 Git 配置。
2. 在「账号管理」里添加账号，例如「公司」和「个人」。每个账号填写提交姓名、邮箱和一个或多个登录方式。
3. 在「仓库管理」里打开仓库，核对推送目标和「应用后」的内容，选择账号后点「设为常用并应用」。
4. 需要临时换号时，选择另一个账号，点「仅切换当前账号」。之后点「恢复常用」切回。

切换只影响之后的提交，已有提交的署名不会改变。

## 命令行

命令行工具在应用包内，和窗口共用同一份资料库。使用发布包时，把它所在的目录加入 `PATH`：

```sh
export PATH="/Applications/GitPick.app/Contents/Helpers:$PATH"
```

从源码构建时，也可以使用项目根目录的 `gitpick` 脚本：

```sh
export PATH="$PWD:$PATH"       # 在 GitPick 项目目录执行
gitpick list                   # 列出账号
cd /path/to/your/repo
gitpick status                 # 当前仓库的署名、登录方式和账号
gitpick bind 公司              # 设为常用并应用
gitpick use 个人               # 临时切换
gitpick preferred              # 恢复常用
gitpick undo                   # 撤销上次切换
```

## 文档

- [使用手册](docs/使用手册.md)：全部功能和行为细节，包括 SSH、HTTPS 托管、JetBrains IDE 设置、隔离范围与恢复。
- [IDEA 和 VS Code 同仓库 HTTPS 换号实测](docs/HTTPS-IDE-实测.md)：两款 IDE 的推送记录和复现步骤。
- [安全策略](SECURITY.md)：如何报告漏洞。

## 工作原理

| 切换内容 | GitPick 写入的位置 |
| --- | --- |
| 提交署名 | 仓库的 `user.name` 和 `user.email` |
| SSH 身份 | 仓库的 `core.sshCommand`，按主机和端口分派所选私钥 |
| HTTPS 系统凭据 | 仓库的 `credential.<地址>.username`，凭据仍由系统或 IDE 提供 |
| HTTPS 托管 | 仓库专用的凭据助手配置，令牌保存在 macOS 钥匙串 |
| 账号、仓库和切换历史 | `~/Library/Application Support/GitPick/accounts.json`，不包含令牌 |

## 开发

| 目录或文件 | 内容 |
| --- | --- |
| `Sources/` | 应用源码：界面、Git 配置引擎、资料库、HTTPS 托管和 IDE 设置 |
| `Tools/` | 命令行工具、凭据助手、图标生成脚本和 `Info.plist` |
| `Tests/` | 可执行的测试程序和端到端脚本 |
| `docs/` | 使用手册和实测记录 |
| `build.sh`、`test.sh` | 构建和测试脚本 |

运行测试：

```sh
./test.sh
GITPICK_TEST_HTTPS=1 ./test.sh   # 另外通过本机环回 HTTPS 服务验证真实推送
```

测试只使用临时仓库、临时密钥和隔离的假令牌，不读取你的 Git 配置、资料库或钥匙串。

## 参与贡献

欢迎提交 Issue 和 Pull Request。

- 提交前请运行 `./test.sh`，并为行为变更补充测试。
- 项目不引入第三方依赖，只使用系统框架和系统自带的命令行工具。
- 界面文字使用中文，代码注释使用英文。
- 报告问题时请去掉令牌、邮箱和本机路径。安全问题请按[安全策略](SECURITY.md)私下报告。

## 许可证

本项目基于 [MIT 许可证](LICENSE) 发布。

## 声明

GitPick 是独立的开源项目，与 GitHub、GitLab、Gitee、JetBrains 和 Microsoft 没有关联。文中提到的产品名称和商标归各自所有者所有。
