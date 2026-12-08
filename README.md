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
        <li><strong>任一电脑可作为主机</strong>：Mac 或 Windows 运行 <code>server.py</code>（Python 3 标准库 + SQLite），其他设备通过连接地址加入同一剪贴板。</li>
        <li><strong>原生磨砂形态</strong>：Mac 吸附顶部状态栏 / 拖出独立窗；Windows 常驻右下角托盘 / <code>Alt+G</code> 呼出。</li>
        <li><strong>离线原生预览</strong>：Windows 下载解压后直接双击 <a href="windows-app/Preview.vbs"><code>windows-app/Preview.vbs</code></a>，无需启动 Mac 服务即可体验真实磨砂窗口。</li>
      </ul>
    </td>
  </tr>
</table>

## 快速开始

1. 让设备加入同一个局域网。在一台电脑上打开 I’s hole，选择 **作为主机**。主机需要 Python 3.9+，共享内容保存在主机上。
2. 在剪贴板右上角打开 **共享连接地址**，复制含口令的完整链接。保持主机应用运行，窗口可收起到托盘或菜单栏。
3. 其他电脑选择 **连接主机**，粘贴完整链接，以后会自动连接。只填 IP 时默认使用 `8765` 端口，首次访问会要求输入口令。浏览器也可直接打开完整链接。
4. **过程中无缝切主机**：在客户端右上角 🔗 弹窗（或托盘/菜单栏右键「连接设置」）中可看到局域网自动发现的在线主机；点击 **接管为主机** 会自动同步当前主机的全部消息、置顶与附件，并通知其他已连接设备与浏览器自动切换到新主机。Windows 主机如出现防火墙提示，允许 Python 在专用网络上通信。

### Mac

```bash
./macos-app/build.sh       # 编译原生菜单栏应用（macOS 26+ 用原生 Liquid Glass，旧版自动磨砂）
open "./I’s hole.app"      # 启动后常驻顶部状态栏圆环图标，点击弹出，拖顶栏可脱离为独立窗
```

### Windows（托盘磨砂客户端）

双击 [`windows-app/IsHole.vbs`](windows-app/IsHole.vbs) 启动。排错用 `IsHole-Debug.bat`，运行 `Create-Shortcuts.ps1` 可创建圆环桌面和开始菜单快捷方式。客户端需要 Microsoft Edge WebView2 Runtime；Windows 11 自动启用原生亚克力磨砂与圆角。

也可以在主机上用 `python3 server.py` 或 `python server.py` 单独运行服务，默认监听 `8765` 并打印共享地址。

## 交互与快捷键

| 场景 | 操作 |
| --- | --- |
| 发送文字 / 截图 / 文件 | `Enter` 直接发送（`Shift+Enter` 换行）；支持直接 `⌘V` / `Ctrl+V` 贴图或拖拽文件（单文件 ≤ 20 MB） |
| 呼出 / 收起窗口 | Mac 点顶部状态栏圆环图标；Windows 点托盘图标或按 `Alt+G`（快捷方式绑定 `Ctrl+Alt+G`） |
| 吸附 ↔ 独立窗 / 置顶 | 右上角按钮切换；Mac 可直接拖顶栏空白处脱离，右键状态栏/托盘图标可快速切换 |
| 实时状态与强刷同步 | 点左上角 **状态灯 + 刷新胶囊** 查看实时连接与延迟、全量拉取消息并自动补发断网/卡顿时暂存的待发消息 |
| 复制 / 置顶 / 搜索 | 卡片右上角一键复制（兼容纯 HTTP）、置顶、删除；顶栏放大镜展开搜索 |

## 接口与 MCP（AI / 自动化速查）

> 鉴权：首次运行在 `data/config.json` 生成 6 位口令，接口通过 `X-Board-Key`、`Authorization: Bearer` 或 `?key=` 校验。

| 协议 | 入口 | 用途 |
| --- | --- | --- |
| REST | `GET /health` · `GET /api/whoami` | 健康检查、设备识别与当前局域网连接信息 |
| REST | `GET /api/messages?since_id=&q=` · `POST /api/messages` | 增量拉取 / 搜索 / 发送文本 |
| REST | `POST /api/upload` · `GET /api/files/<name>` | 上传 / 下载附件（Headers：`X-File-Name`、`X-File-Mime`、`X-Sender`、`X-Caption`） |
| REST | `PATCH /api/messages/<id>/pin` · `DELETE /api/messages/<id>` · `POST /api/clear` | 置顶、删除单条、清空非置顶 |
| REST | `GET /api/peers?refresh=1` · `GET /api/export` · `POST /api/import` | 局域网 UDP (`:8766`) 在线主机发现、快照导出与幂等合并导入 |
| REST | `POST /api/handoff` · `POST /api/shutdown` | 广播切换至新主机（轮询自动携带）与本机安全停服（仅 loopback） |
| MCP | `POST /mcp`（Streamable HTTP） | 提供 `ping_mac`、`read_board(limit?)`、`post_board(content, sender?)` |

## 目录索引

| 路径 | 职责 |
| --- | --- |
| [`server.py`](server.py) | HTTP 服务、SQLite 存储、鉴权、附件读写与 `/mcp` 端点 |
| [`index.html`](index.html) | Mac / Windows / 浏览器共用的 Liquid Glass 前端与桥接脚本 |
| [`macos-app/`](macos-app/) | `GlassBoard.swift`（AppKit + WKWebView + `NSGlassEffectView`）与 `build.sh` |
| [`windows-app/`](windows-app/) | `IsHole.vbs` / `Preview.vbs`、C# WebView2 宿主、磨砂合成与 `GlassBoard.css/js` |
| `data/` | 本机运行数据（`board.db`、`config.json`、`uploads/`，已 `.gitignore` 不入库） |
