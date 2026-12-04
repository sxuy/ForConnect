# ForConnect

ForConnect 让你用 iPhone 或 iPad 接着做 Mac 上的 Codex 项目。出门后，家里或办公室的 Mac 保持联网，你就能在手机上打开已有会话，让 Codex 继续修改代码或运行测试，随时查看进度。到了验收环节，可以直接操作 Mac，或在手机上全屏试用 Mac 上运行的 iPhone 模拟器。

## 你可以用它做什么

- **接续桌面会话。** 在移动端查看 Mac 上的 Codex 项目（Project）、会话（Session）和聊天记录，在同一个会话里继续发消息、实时追踪思考与工具链、审批权限或查看文件改动。回到桌面后，可以无缝接着处理任务。
- **发指令或开终端。** 在聊天室里让 Codex 执行任务、查看回复；需要亲自检查构建输出或手动运行命令时，可以打开 Mac 上的远程终端。
- **给项目打语音电话。** 通过语音与远程 Codex 交互。使用 ChatGPT 订阅语音时，账号和 CLI 需要支持实时语音，可用额度随订阅而定。也可以配置第三方实时语音模型，所选服务会收到通话音频和接续项目所需的会话、工作区上下文。
- **打开远程桌面做验收。** 直接操作 Mac，在编辑器、终端等窗口之间切换，也可以边看桌面边和 Codex 聊天。在 Mac 上打开 Xcode 模拟器后，点远程桌面底部的「模拟器」，即可按设备屏幕比例全屏交互。用悬浮按钮回到模拟器主屏幕，或退出到 Mac 桌面。
- **扫码直连配对。** 使用 ForConnect 客户端扫描 Host 显示的二维码或输入八位配对码即可完成端到端加密配对，无需单独配置 VPN 或端口转发。

## 聊天室里的 Codex 和 Git

在 Mac Host 的「项目聊天」或已配对设备的项目聊天室里，输入 `/model`、`/effort` 或 `/permissions` 打开 Codex 配置。点击分支图标或输入 `/git`、`/diff` 打开当前项目的 Git 工作区。某一轮出现「查看本轮 Codex Changes」时，点开即可按文件查看该轮的增删行。

| 内容 | Host 和 Client 如何同步 |
| --- | --- |
| 模型、思考等级、访问权限和审批策略 | Host 从 Mac 上的 Codex CLI 读取模型、各模型支持的档位和权限配置。任一端保存时，Host 按版本写入用户配置，回读成功后推送给本机和已连接的客户端。两端同时编辑时，较旧的草稿会收到冲突提示。Mac 上直接修改配置文件时，Host 约每秒检查一次文件变化，另有约 60 秒的定期重读。 |
| Codex Changes | ForConnect 接管的文字轮次收到 Codex 差异事件后，立即刷新同一会话，并在 Host 保存最近的逐轮差异。打开历史会话时优先恢复该轮快照，也可以从 Codex 已记录的文件修改恢复差异。前台聊天室约每 10 秒检查官方桌面会话的进展，安静会话约每 60 秒复查。预览上限为每轮 96 KiB。 |
| 附件 | 发送前的选择和附言草稿保存在当前设备。发送后，原件通过独立 WebRTC 文件通道送达 Mac。Host 将文件名、大小和附言发给同一会话的在线设备，重连后可随历史恢复。其他设备点「取回附件」即可取回 Mac 上仍可用的原件。模型支持的图片和音频可作为原生输入，其他文件以 Mac 本地路径交给 Codex，读取范围由该轮权限决定。 |
| Git 工作区 | Git 操作在项目所在的 Mac 执行。可以查看工作区、暂存区和最近提交的差异，逐文件或全部暂存、取消暂存、提交、创建或切换本地分支，以及对已有上游快进拉取、普通推送。操作完成后 Host 通知同项目的客户端刷新。打开的面板也约每 5 秒检查其他程序产生的变化。项目位于仓库子目录时，暂存和差异限于该目录，提交、分支和远端操作需要打开仓库根目录。 |

配置页修改 Mac 的用户默认值。ForConnect 启动或恢复文字轮次时会读取项目的有效配置，项目覆盖和组织策略仍然生效。需要审批时，发起这一轮的设备会收到请求。设备离线或 120 秒内未答复时，Host 会拒绝该请求。正在运行的轮次沿用启动时的设置。若官方桌面独占会话，桌面空闲且支持排队时可以接收新消息，由该会话决定模型、权限和审批位置。桌面仍在处理上一轮时，聊天室会提示稍后重试。官方桌面历史里的附件可能只有名称或占位符，可取回的原件由 ForConnect 接收并登记。

聊天与配置使用已配对的加密连接。断线时可阅读本地缓存，重连后重新获取配置和已选项目目录，并为打开的会话补读消息。Git 写操作需要在线确认。Git 面板显示 Mac 上当前的仓库状态，包含用户及其他工具的修改，每轮 Changes 则保留 Codex 为该轮提供的记录。

## 运行条件

| 组件 | 要求 |
| --- | --- |
| Mac 主机 | macOS 15 或更高版本，运行 ForConnectHost 并保持联网。项目会话使用桌面 Codex 和已登录、支持 `app-server` 的 Codex CLI。 |
| 移动设备 | iOS 18 或 iPadOS 18 及以上，运行 ForConnectClient。 |
| 网关服务器 | 可供两端访问的 HTTPS 地址，支持 WebSocket 升级。网关负责配对、信令、项目消息和来电推送。 |
| 构建工具 | 用 XcodeGen 生成工程，用 Xcode 构建和签名 Apple 应用。网关可使用 Go 1.24 或 Docker 构建。 |

## 首次连接

1. **启动网关。** 在仓库根目录运行以下命令。网关默认监听 `127.0.0.1:8080`，用支持 WebSocket 升级的 HTTPS 反向代理将公网地址转发至该端口。使用 `Server/Dockerfile` 部署时，将可写数据卷挂载到 `/data`。

   ```sh
   cd Server
   go test ./...
   go run ./cmd/forconnect
   ```

2. **生成工程并配置真机签名。** 安装 XcodeGen（如 `brew install xcodegen`），在仓库根目录运行 `xcodegen generate`。将 `Config/Service.example.xcconfig` 复制为 `Config/Service.local.xcconfig` 并填入 HTTPS 网关地址。签名团队可填在 `Config/Signing.local.xcconfig`，参考同目录的签名示例。打开生成的 `ForConnect.xcodeproj`，为真机设置自己的 Bundle ID，并确保推送、钥匙串组和扩展标识匹配。修改公共工程定义 `project.yml` 后需重新生成工程，直接在 Xcode 中做的个人调整可能被覆盖。
3. **运行主机与客户端。** 在 Mac 上运行 `ForConnectHost`，开启远程访问，并授予屏幕录制和辅助功能权限。在 iPhone 或 iPad 上运行 `ForConnectClient`，扫描 Host 显示的二维码。两端使用同一网关时，也可以输入八位配对码。
4. **验证连接。** 在手机上选择 Mac 上已有的 Codex 项目和会话，发一条消息并查看回复。再打开远程桌面，试着点击 Mac 上的窗口。桌面音视频通过 WebRTC UDP 直连，两端网络无法建立直连时，远程桌面将无法连接。

### 网关选项

- `FC_STUN_URLS` 接受以逗号分隔的 STUN 地址，例如 `stun:stun.example.org:3478`。请替换为可用服务。
- `FC_DATABASE` 指定 SQLite 文件路径。设置 `FC_ALLOW_SELF_HOST_REGISTRATION=0` 可要求主机注册经过审批，然后在同一数据库上用 `-pending-hosts` 查看申请，用 `-approve-host <设备标识>` 批准主机。
- iPhone 后台来电需要设置 `FC_VOIP_CERT_FILE`、`FC_VOIP_KEY_FILE` 和 `FC_APNS_BUNDLE_ID`，分别指向 VoIP 推送证书、对应的私钥文件和客户端 Bundle ID。

## 待解决问题

- 支持通过 Tailscale 虚拟组网连接设备。
- 提高桌面与移动端会话同步的稳定性，完善会话配置。

## 许可证

ForConnect 采用 [MIT 许可证](LICENSE)。项目使用的第三方组件及许可见[第三方组件说明](THIRD_PARTY_NOTICES.md)。

## 参与项目

提交问题或改动前，请阅读[贡献指南](CONTRIBUTING.md)。安全问题请参阅[私密报告说明](SECURITY.md)。

## 项目文件结构

```text
ForConnect/
├── .github/                  # CI 工作流与协作模板
├── Apps/
│   ├── Client/                # iPhone、iPad 客户端与聊天界面
│   ├── Host/                  # Mac 主机、桌面采集与 Codex 接入
│   ├── Shared/                # 传输、配对、远程终端等共享代码
│   ├── DesktopActivity/       # 远程桌面实时活动扩展
│   └── LiveActivityShared/    # 实时活动共享类型
├── Config/                    # 应用权限、签名和网关配置示例
├── Native/                    # 音频、显示、授权、锁屏与终端原生组件
├── Packages/ForConnectCore/   # 两端共用的 Swift 核心协议
├── Scripts/                   # 工程与构建辅助脚本
├── Server/
│   ├── cmd/forconnect/        # Go 网关入口
│   ├── internal/gateway/      # 配对、信令和来电推送服务
│   └── Dockerfile             # 网关容器构建文件
├── TestsNative/Client/        # 客户端原生测试
├── Tools/                     # Mac 锁屏使用与隐私保护辅助程序
├── Licenses/                  # 随项目分发的第三方许可证
├── LICENSE                    # MIT 许可证
├── THIRD_PARTY_NOTICES.md     # 第三方组件说明
├── project.yml                # XcodeGen 工程定义
└── README.md
```
