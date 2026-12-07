# I’s hole

Mac 与 Windows 共用的局域网液态玻璃粘贴板：零外部依赖，支持文本、截图、文件实时互传，并内置 Streamable HTTP MCP 接口供 AI Agent 读写。

<table>
  <tr>
    <td width="300" align="center" valign="middle">
      <img src="docs/screenshots/macos-board.jpg" width="275" alt="macOS 菜单栏吸附液态玻璃窗口（演示数据）" />
    </td>
    <td valign="middle">
      <img src="docs/screenshots/architecture.svg" width="100%" alt="I’s hole 架构图：macOS 宿主与菜单栏应用、局域网 HTTP/MCP、Windows WebView2 客户端" />
      <br /><br />
      <ul>
        <li><strong>单服务双端</strong>：Mac 运行 <code>server.py</code>（Python 3 标准库 + SQLite），Mac 与 Windows 渲染同一份 <code>index.html</code>。</li>
        <li><strong>原生磨砂形态</strong>：Mac 吸附顶部状态栏 / 拖出独立窗；Windows 常驻右下角托盘 / <code>Alt+G</code> 呼出。</li>
        <li><strong>离线原生预览</strong>：Windows 下载解压后直接双击 <a href="windows-app/Preview.vbs"><code>windows-app/Preview.vbs</code></a>，无需启动 Mac 服务即可体验真实磨砂窗口。</li>
      </ul>
    </td>
  </tr>
</table>

## 快速开始

### Mac（服务端 + 菜单栏客户端）

```bash
./start.sh                 # 启动服务（默认 :8765，终端打印 Mac / Windows / MCP 地址与 6 位口令）
./macos-app/build.sh       # 编译原生菜单栏应用（macOS 26+ 用原生 Liquid Glass，旧版自动磨砂）
open "./I’s hole.app"      # 启动后常驻顶部状态栏圆环图标，点击弹出，拖顶栏可脱离为独立窗
```

### Windows（托盘磨砂客户端）

1. 复制 [`windows-app/config.example.txt`](windows-app/config.example.txt) 为 `windows-app/config.txt`，填入 Mac 终端打印的 **Windows URL**。
2. 双击 [`windows-app/IsHole.vbs`](windows-app/IsHole.vbs) 启动（排错用 `IsHole-Debug.bat`；运行 `Create-Shortcuts.ps1` 可创建圆环桌面/开始菜单快捷方式）。
3. 依赖系统自带 Microsoft Edge WebView2 Runtime；Windows 11 自动启用原生亚克力磨砂与圆角。

## 交互与快捷键

| 场景 | 操作 |
| --- | --- |
| 发送文字 / 截图 / 文件 | `Enter` 直接发送（`Shift+Enter` 换行）；支持直接 `⌘V` / `Ctrl+V` 贴图或拖拽文件（单文件 ≤ 20 MB） |
| 呼出 / 收起窗口 | Mac 点顶部状态栏圆环图标；Windows 点托盘图标或按 `Alt+G`（快捷方式绑定 `Ctrl+Alt+G`） |
| 吸附 ↔ 独立窗 / 置顶 | 右上角按钮切换；Mac 可直接拖顶栏空白处脱离，右键状态栏/托盘图标可快速切换 |
| 复制 / 置顶 / 搜索 | 卡片右上角一键复制（兼容纯 HTTP）、置顶、删除；顶栏放大镜展开搜索 |

## 接口与 MCP（AI / 自动化速查）

> 鉴权：首次运行在 `data/config.json` 生成 6 位口令，接口通过 `X-Board-Key`、`Authorization: Bearer` 或 `?key=` 校验。

| 协议 | 入口 | 用途 |
| --- | --- | --- |
| REST | `GET /health` · `GET /api/whoami` | 健康检查、设备识别与当前局域网连接信息 |
| REST | `GET /api/messages?since_id=&q=` · `POST /api/messages` | 增量拉取 / 搜索 / 发送文本 |
| REST | `POST /api/upload` · `GET /api/files/<name>` | 上传 / 下载附件（Headers：`X-File-Name`、`X-File-Mime`、`X-Sender`、`X-Caption`） |
| REST | `PATCH /api/messages/<id>/pin` · `DELETE /api/messages/<id>` · `POST /api/clear` | 置顶、删除单条、清空非置顶 |
| MCP | `POST /mcp`（Streamable HTTP） | 提供 `ping_mac`、`read_board(limit?)`、`post_board(content, sender?)` |

## 目录索引

| 路径 | 职责 |
| --- | --- |
| [`server.py`](server.py) | HTTP 服务、SQLite 存储、鉴权、附件读写与 `/mcp` 端点 |
| [`index.html`](index.html) | Mac / Windows / 浏览器共用的 Liquid Glass 前端与桥接脚本 |
| [`macos-app/`](macos-app/) | `GlassBoard.swift`（AppKit + WKWebView + `NSGlassEffectView`）与 `build.sh` |
| [`windows-app/`](windows-app/) | `IsHole.vbs` / `Preview.vbs`、C# WebView2 宿主、磨砂合成与 `GlassBoard.css/js` |
| `data/` | 本机运行数据（`board.db`、`config.json`、`uploads/`，已 `.gitignore` 不入库） |
