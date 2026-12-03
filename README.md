# ForConnect

ForConnect 让你用 iPhone 或 iPad 接着做 Mac 上的 Codex 项目。出门后，家里或办公室的 Mac 保持联网，你就能在手机上打开已有会话，让 Codex 继续修改代码或运行测试，随时查看进度。到了验收环节，可以直接操作 Mac，或在手机上全屏试用 Mac 上运行的 iPhone 模拟器。

## 你可以用它做什么

- **接续桌面会话。** 在移动端查看 Mac 上的 Codex 项目（Project）、会话（Session）和聊天记录，在同一个会话里继续发消息。回到桌面后，可以接着处理在手机上推进的任务。聊天室的交互参考 Telegram iOS。
- **发指令或开终端。** 在聊天室里让 Codex 执行任务、查看回复；需要亲自检查构建输出或手动运行命令时，可以打开 Mac 上的远程终端。
- **给项目打语音电话。** 通过语音与远程 Codex 交互。使用 ChatGPT 订阅语音时，账号和 CLI 需要支持实时语音，可用额度随订阅而定。也可以配置第三方实时语音模型，所选服务会收到通话音频和接续项目所需的会话、工作区上下文。
- **打开远程桌面做验收。** 直接操作 Mac，在编辑器、终端等窗口之间切换，也可以边看桌面边和 Codex 聊天。在 Mac 上打开 Xcode 模拟器后，点远程桌面底部的「模拟器」，即可按设备屏幕比例全屏交互。用悬浮按钮回到模拟器主屏幕，或退出到 Mac 桌面。
- **从常用聊天软件接入。** 在 Host 的「消息调度」绑定个人微信或 Telegram Bot 后，可以从对应的聊天入口给 Mac 发指令。使用 ForConnect 客户端时，手机扫码即可配对，无需单独配置 VPN 或端口转发。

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
│   ├── internal/gateway/      # 配对、信令、推送和消息渠道
│   └── Dockerfile             # 网关容器构建文件
├── TestsNative/Client/        # 客户端原生测试
├── Tools/                     # Mac 锁屏使用与隐私保护辅助程序
├── Licenses/                  # 随项目分发的第三方许可证
├── LICENSE                    # MIT 许可证
├── THIRD_PARTY_NOTICES.md     # 第三方组件说明
├── project.yml                # XcodeGen 工程定义
└── README.md
```
