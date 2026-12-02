# ForConnect

从 iPhone、iPad 或另一台 Mac 连接自己的 Mac，操作桌面、向 Codex 输入任务或发起项目语音通话。

## 网关

在 Server 目录运行 `go test ./...` 和 `go run ./cmd/forconnect`。网关默认监听 127.0.0.1:8080。用 HTTPS 反向代理转发到该端口，并支持 WebSocket 升级。也可以在该目录构建 Docker 镜像，将可写数据卷挂载到 /data。

- FC_STUN_URLS 可设置为逗号分隔的 STUN 地址，例如 `stun:stun.example.org:3478`，请换成可用服务。桌面媒体使用原生 WebRTC UDP 直连。两端网络无法建立直连时，桌面连接失败。
- FC_DATABASE 指定 SQLite 文件。若仅允许批准过的主机注册，设置 FC_ALLOW_SELF_HOST_REGISTRATION=0，在同一数据库上运行 `-pending-hosts` 与 `-approve-host <设备标识>`。
- iPhone 后台来电需要 FC_VOIP_CERT_FILE、FC_VOIP_KEY_FILE 和 FC_APNS_BUNDLE_ID。设置为自己的 VoIP 推送证书、公钥证书对应的私钥文件和客户端 Bundle ID。

## 应用

1. 在 Config 中将 Service.example.xcconfig 复制为 Service.local.xcconfig，填入自己的 HTTPS 网关。两端使用同一配置即可使用八位配对码。Host 也支持填写服务地址并生成完整邀请链接。
2. 打开 ForConnect.xcodeproj，为真机目标设置自己的签名团队和可签名的 Bundle ID。推送、钥匙串组和扩展标识需与应用匹配。工程定义在 project.yml，变更后运行 `xcodegen generate`。
3. 在 macOS 15 或以上运行 ForConnectHost，允许屏幕录制和辅助功能。在 iOS 18 或以上运行 ForConnectClient，扫描 Host 显示的二维码。
4. 在 Host 安装并登录支持 app-server 的 Codex CLI。配对后选择项目发送消息或拨号。订阅语音需要支持实时语音的账号和 CLI。使用第三方语音时，所选提供方会收到音频及用于接续项目的会话与工作区上下文。

桌面采集长边上限为 1920 像素，目标 30 fps，优先 HEVC，支持 H.264 兼容回退。网关处理配对、信令、加密项目消息及来电推送。

[项目许可](LICENSE) · [第三方组件](THIRD_PARTY_NOTICES.md)
