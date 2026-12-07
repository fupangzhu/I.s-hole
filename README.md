# I’s hole

I’s hole 是一块给 Mac 和 Windows 共用的局域网粘贴板。你可以在一台电脑上发一段文字、一张截图或一个文件，再到另一台电脑复制或下载。适合在两台设备之间手动交接资料，也可以用来在两个 Agent 的对话之间转交提示词和结果。

## 打开原生界面

在 Windows 上[下载仓库 ZIP](https://github.com/fupangzhu/I.s-hole/archive/refs/heads/main.zip)并解压，双击 [`windows-app/Preview.vbs`](windows-app/Preview.vbs)。

它会打开实际的 I’s hole 桌面窗口，按当前显示器的缩放渲染玻璃边框。可以用演示消息试试复制、搜索、置顶和附件下载，也可以发送自己的内容。预览数据在本次运行内保留，启动时无需 Mac 服务。

## 开始使用

### 在 Mac 上启动共享板

在仓库根目录运行：

```bash
./start.sh
```

服务用 Python 3 标准库运行，默认端口为 `8765`。首次启动会生成六位口令，终端会打印 Mac、Windows 和 MCP 的地址。在 Mac 浏览器打开 **Mac URL** 就可以用。

如果希望从菜单栏呼出，也可以构建原生客户端：

```bash
./macos-app/build.sh
open "./I’s hole.app"
```

构建需要包含 macOS 26 SDK 的 Swift 工具链。原生应用支持菜单栏吸附和独立悬浮窗口，在 macOS 26 上使用系统液态玻璃，旧版使用系统磨砂。应用会复用已经运行的服务，也可以从仓库目录启动服务。

### 在 Windows 上打开

1. 把 [`windows-app/config.example.txt`](windows-app/config.example.txt) 复制为同目录的 `config.txt`，将 `URL=` 后的值换成 Mac 终端打印的 **Windows URL**。
2. 双击 [`IsHole.vbs`](windows-app/IsHole.vbs)。需要查看启动输出时，运行 [`IsHole-Debug.bat`](windows-app/IsHole-Debug.bat)。
3. 用 `Alt+G` 或右下角托盘图标呼出、收起。右上角按钮切换独立窗口和置顶。独立模式下，拖工具栏空白处移动窗口，拖边缘调整大小。

客户端使用 Microsoft Edge WebView2 Runtime，Windows 11 提供原生磨砂效果。可运行 [`Create-Shortcuts.ps1`](windows-app/Create-Shortcuts.ps1) 创建黑色圆环的桌面和开始菜单图标。桌面快捷方式绑定 `Ctrl+Alt+G`。

## 传一段内容

在输入区粘贴文字或截图，或用回形针选择附件。点发送，也可以用 `⌘+Enter` 或 `Ctrl+Enter` 发送文字。另一台设备会看到这条消息，点击复制按钮取走文字，点击附件名下载文件。单个附件上限为 20 MB，常用内容可以置顶，历史内容可以搜索。

## 给 Agent 使用

把 Mac 终端打印的 **MCP URL** 添加到支持 Streamable HTTP 的客户端，即可对同一块板调用：

| 工具 | 用途 |
| --- | --- |
| `ping_mac` | 检查客户端是否连到 Mac 服务 |
| `read_board` | 读取最近的消息 |
| `post_board` | 发送一条文字消息 |

## 项目结构

| 位置 | 负责什么 |
| --- | --- |
| [`server.py`](server.py) | 提供共享板页面、消息与附件接口和 MCP，使用 SQLite 保存消息 |
| [`index.html`](index.html) | Mac、Windows 和浏览器共用的消息界面 |
| [`macos-app/`](macos-app/) | Swift、AppKit 和 WKWebView 菜单栏客户端 |
| [`windows-app/`](windows-app/) | PowerShell 启动器、C# 托盘和窗口宿主、WebView2 运行库接口及 Windows 玻璃样式 |

两端渲染的是 Mac 服务提供的同一张页面。改消息和附件交互看 `index.html`；改 Windows 圆角、亮边和阴影看 `windows-app/GlassBoard.css`，原生磨砂合成在 `windows-app/GlassBoardBackdrop.cs`。服务运行时的口令、数据库和上传文件存放在本机的 `data/`。
