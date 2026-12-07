# I's hole

一个极简的局域网跨设备液态玻璃粘贴对话板（Mac ↔ Windows），零外部依赖，支持文本/代码/截图/文件实时互传，同时内置轻量 Streamable HTTP MCP 接口。

## 特性

- **零依赖后端（Python 标准库 + SQLite）**：实时同步、置顶、搜索、截图/文件互传（上限 20MB）、6 位局域网访问口令保护。
- **Apple Liquid Glass 极简前端**：少文字、图标化胶囊交互、支持非 HTTPS 局域网一键复制、支持 PWA 安装为桌面独立窗口。
- **macOS 原生客户端（`macos-app/`）**：基于 Swift + 原生 `NSGlassEffectView` / `NSVisualEffectView`，支持 **顶部状态栏吸附** 与 **桌面独立悬浮窗口** 一键切换。
- **Windows 零依赖托盘客户端（`windows-app/`）**：免安装、免管理员权限，常驻右下角系统托盘，支持 **托盘吸附 / 独立窗口 / 始终置顶 / `Alt + G` 全局快捷键**。
- **内置 MCP 接口（`/mcp`）**：支持 Streamable HTTP，暴露 `ping_mac`、`read_board`、`post_board` 三个工具。

## 快速开始

### 1. Mac 端启动服务

```bash
./start.sh
```

首次启动会自动在 `data/config.json` 生成 6 位访问口令，并在终端打印 Mac 与 Windows 访问地址。

### 2. 编译并启动 macOS 原生客户端

```bash
./macos-app/build.sh
open ./GlassBoard.app
```

### 3. Windows 端使用

1. 将 `windows-app/config.example.txt` 复制为 `windows-app/config.txt`，填入 Mac 局域网 IP 和 6 位口令。
2. 双击 `windows-app/GlassBoard.vbs` 无黑框启动（或使用 `GlassBoard-Debug.bat`）。
3. 按 `Alt + G` 可随时在任意窗口呼出或隐藏。

## 目录结构

```text
.
├── server.py                  # Python 零依赖后端 + SQLite + /mcp
├── index.html                 # Apple Liquid Glass 极简前端
├── start.sh                   # Mac 端启动脚本
├── macos-app/
│   ├── GlassBoard.swift       # macOS 状态栏 + 独立窗口原生客户端
│   └── build.sh               # Swift 编译打包脚本
└── windows-app/
    ├── GlassBoard.ps1         # Windows 系统托盘客户端主程序
    ├── GlassBoard.vbs         # 无黑框启动入口
    ├── GlassBoard-Debug.bat   # 调试启动入口
    ├── config.example.txt     # 连接配置模板
    └── 使用说明.txt
```
