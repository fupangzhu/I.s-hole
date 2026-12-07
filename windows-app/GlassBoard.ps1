param(
    [string]$ConfigPath = ""
)

$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ConfigPath) {
    $ConfigPath = Join-Path $scriptDir "config.txt"
}

$targetUrl = "http://127.0.0.1:8765/?key=YOUR_PASSCODE&native=win"
if (Test-Path $ConfigPath) {
    foreach ($line in (Get-Content $ConfigPath -Encoding UTF8)) {
        $trim = $line.Trim()
        if ($trim.StartsWith("URL=")) {
            $val = $trim.Substring(4).Trim()
            if ($val) { $targetUrl = $val }
        }
    }
}

$csharp = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

public class GlassBoardWinHost : ApplicationContext
{
    private const int SW_HIDE = 0;
    private const int SW_SHOW = 5;
    private const int SW_RESTORE = 9;
    private const uint SWP_NOACTIVATE = 0x0010;
    private const uint SWP_NOMOVE = 0x0002;
    private const uint SWP_NOSIZE = 0x0001;
    private const uint SWP_SHOWWINDOW = 0x0040;
    private static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
    private static readonly IntPtr HWND_NOTOPMOST = new IntPtr(-2);

    private const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
    private const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
    private const int DWMWA_CAPTION_COLOR = 35;
    private const int DWMWCP_ROUND = 2;

    private const int WM_HOTKEY = 0x0312;
    private const uint MOD_ALT = 0x0001;
    private const uint VK_G = 0x47;

    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")]
    private static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")]
    private static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")]
    private static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);
    [DllImport("user32.dll")]
    private static extern bool UnregisterHotKey(IntPtr hWnd, int id);
    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool DestroyIcon(IntPtr hIcon);

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    private class HotkeyWindow : NativeWindow, IDisposable
    {
        private Action onHotkey;
        public HotkeyWindow(Action callback)
        {
            this.onHotkey = callback;
            CreateHandle(new CreateParams());
            RegisterHotKey(this.Handle, 1, MOD_ALT, VK_G);
        }
        protected override void WndProc(ref Message m)
        {
            if (m.Msg == WM_HOTKEY && m.WParam.ToInt32() == 1)
            {
                if (onHotkey != null) onHotkey();
            }
            base.WndProc(ref m);
        }
        public void Dispose()
        {
            UnregisterHotKey(this.Handle, 1);
            DestroyHandle();
        }
    }

    private readonly string boardUrl;
    private readonly NotifyIcon trayIcon;
    private readonly System.Windows.Forms.Timer watchTimer;
    private readonly Control invoker;
    private readonly HotkeyWindow hotkeyWindow;
    private readonly ToolStripMenuItem modeMenuItem;
    private readonly ToolStripMenuItem floatMenuItem;
    private TcpListener bridgeListener;
    private Thread bridgeThread;
    private volatile bool running = true;

    private IntPtr appHwnd = IntPtr.Zero;
    private bool isDetached = false;
    private bool isAlwaysOnTop = false;
    private bool isWindowVisible = false;
    private DateTime lastShowTime = DateTime.MinValue;
    private Rectangle savedDetachedRect = Rectangle.Empty;

    public GlassBoardWinHost(string url)
    {
        this.boardUrl = url;
        this.invoker = new Control();
        IntPtr unusedHandle = this.invoker.Handle;

        ContextMenuStrip menu = new ContextMenuStrip();
        ToolStripMenuItem showItem = new ToolStripMenuItem("\u663e\u793a / \u9690\u85cf (Alt+G)");
        showItem.Click += delegate { ToggleVisible(); };

        modeMenuItem = new ToolStripMenuItem("\u5f39\u51fa\u4e3a\u72ec\u7acb\u7a97\u53e3");
        modeMenuItem.Click += delegate { ToggleMode(); };

        floatMenuItem = new ToolStripMenuItem("\u59cb\u7ec8\u60ac\u6d6e\u7f6e\u9876");
        floatMenuItem.Click += delegate { ToggleFloat(); };

        ToolStripMenuItem browserItem = new ToolStripMenuItem("\u5728\u6d4f\u89c8\u5668\u6253\u5f00");
        browserItem.Click += delegate
        {
            try { Process.Start(boardUrl.Replace("&native=win", "").Replace("?native=win&", "?")); } catch { }
        };

        ToolStripMenuItem exitItem = new ToolStripMenuItem("\u9000\u51fa GlassBoard");
        exitItem.Click += delegate { QuitApp(); };

        menu.Items.Add(showItem);
        menu.Items.Add(modeMenuItem);
        menu.Items.Add(floatMenuItem);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(browserItem);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(exitItem);

        trayIcon = new NotifyIcon();
        trayIcon.Icon = CreateGlassIcon();
        trayIcon.Text = "GlassBoard (Alt+G)";
        trayIcon.ContextMenuStrip = menu;
        trayIcon.Visible = true;
        trayIcon.MouseClick += delegate(object sender, MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                ToggleVisible();
            }
        };

        hotkeyWindow = new HotkeyWindow(delegate { ToggleVisible(); });

        StartBridgeServer();

        watchTimer = new System.Windows.Forms.Timer();
        watchTimer.Interval = 220;
        watchTimer.Tick += delegate { WatchWindowState(); };
        watchTimer.Start();

        EnsureAndShow(false);
    }

    private static Icon CreateGlassIcon()
    {
        Bitmap bmp = new Bitmap(32, 32);
        using (Graphics g = Graphics.FromImage(bmp))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.Clear(Color.Transparent);
            using (LinearGradientBrush bg = new LinearGradientBrush(
                new Rectangle(2, 2, 28, 28),
                Color.FromArgb(255, 56, 189, 248),
                Color.FromArgb(255, 99, 102, 241),
                45f))
            {
                using (GraphicsPath gp = RoundedRect(new Rectangle(2, 2, 28, 28), 8))
                {
                    g.FillPath(bg, gp);
                }
            }
            using (SolidBrush glass = new SolidBrush(Color.FromArgb(80, 255, 255, 255)))
            using (GraphicsPath inner = RoundedRect(new Rectangle(6, 6, 20, 20), 5))
            {
                g.FillPath(glass, inner);
            }
            using (Pen bar1 = new Pen(Color.FromArgb(235, 255, 255, 255), 2.5f))
            {
                bar1.StartCap = LineCap.Round;
                bar1.EndCap = LineCap.Round;
                g.DrawLine(bar1, 10, 12, 22, 12);
                g.DrawLine(bar1, 10, 17, 18, 17);
            }
            using (SolidBrush dot = new SolidBrush(Color.FromArgb(255, 52, 211, 153)))
            {
                g.FillEllipse(dot, 18, 18, 7, 7);
            }
        }
        IntPtr hIcon = bmp.GetHicon();
        Icon ic = (Icon)Icon.FromHandle(hIcon).Clone();
        DestroyIcon(hIcon);
        bmp.Dispose();
        return ic;
    }

    private static GraphicsPath RoundedRect(Rectangle r, int radius)
    {
        GraphicsPath path = new GraphicsPath();
        int d = radius * 2;
        path.AddArc(r.X, r.Y, d, d, 180, 90);
        path.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        path.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        path.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    private static string FindBrowserExe()
    {
        string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        string[] candidates = new string[]
        {
            @"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
            @"C:\Program Files\Microsoft\Edge\Application\msedge.exe",
            Path.Combine(localApp, @"Microsoft\Edge\Application\msedge.exe"),
            @"C:\Program Files\Google\Chrome\Application\chrome.exe",
            @"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
            Path.Combine(localApp, @"Google\Chrome\Application\chrome.exe")
        };
        foreach (string p in candidates)
        {
            if (File.Exists(p)) return p;
        }
        return "msedge.exe";
    }

    private static HashSet<IntPtr> SnapshotVisibleWindows()
    {
        HashSet<IntPtr> set = new HashSet<IntPtr>();
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
        {
            if (IsWindowVisible(hWnd)) set.Add(hWnd);
            return true;
        }, IntPtr.Zero);
        return set;
    }

    private static IntPtr FindNewAppWindow(HashSet<IntPtr> before, string browserName)
    {
        IntPtr candidate = IntPtr.Zero;
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
        {
            if (before.Contains(hWnd) || !IsWindowVisible(hWnd)) return true;
            StringBuilder sb = new StringBuilder(256);
            GetWindowText(hWnd, sb, sb.Capacity);
            string title = sb.ToString();
            if (title.IndexOf("GlassBoard", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                candidate = hWnd;
                return false;
            }
            uint pid;
            GetWindowThreadProcessId(hWnd, out pid);
            try
            {
                Process p = Process.GetProcessById((int)pid);
                if (p.ProcessName.Equals(browserName, StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(title))
                {
                    candidate = hWnd;
                }
            }
            catch { }
            return true;
        }, IntPtr.Zero);
        return candidate;
    }

    private void StyleWindowDwm(IntPtr hwnd)
    {
        try
        {
            int dark = 1;
            DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, ref dark, sizeof(int));
            int round = DWMWCP_ROUND;
            DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, ref round, sizeof(int));
            // COLORREF 0x00BBGGRR matching #0b101c
            int caption = 0x001C100B;
            DwmSetWindowAttribute(hwnd, DWMWA_CAPTION_COLOR, ref caption, sizeof(int));
        }
        catch { }
    }

    private bool LaunchBrowserWindow()
    {
        string exe = FindBrowserExe();
        string procName = Path.GetFileNameWithoutExtension(exe);
        string profileDir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            @"GlassBoard\BrowserProfile"
        );
        Directory.CreateDirectory(profileDir);

        HashSet<IntPtr> before = SnapshotVisibleWindows();

        ProcessStartInfo psi = new ProcessStartInfo();
        psi.FileName = exe;
        psi.Arguments = "--app=\"" + boardUrl + "\" --user-data-dir=\"" + profileDir + "\" --window-size=430,640 --disable-features=msEdgeSidebarV2";
        psi.UseShellExecute = false;
        try
        {
            Process.Start(psi);
        }
        catch (Exception ex)
        {
            MessageBox.Show("Failed to launch Edge/Chrome: " + ex.Message, "GlassBoard");
            return false;
        }

        for (int i = 0; i < 50; i++)
        {
            Thread.Sleep(150);
            IntPtr found = FindNewAppWindow(before, procName);
            if (found != IntPtr.Zero)
            {
                appHwnd = found;
                StyleWindowDwm(appHwnd);
                return true;
            }
        }
        return false;
    }

    private Rectangle GetAttachedRect()
    {
        Rectangle wa = Screen.PrimaryScreen.WorkingArea;
        int w = 430;
        int h = Math.Min(650, wa.Height - 24);
        int x = wa.Right - w - 12;
        int y = wa.Bottom - h - 12;
        return new Rectangle(x, y, w, h);
    }

    private Rectangle GetDetachedRect()
    {
        if (!savedDetachedRect.IsEmpty) return savedDetachedRect;
        Rectangle wa = Screen.PrimaryScreen.WorkingArea;
        int w = 460;
        int h = Math.Min(700, wa.Height - 60);
        int x = wa.Right - w - 48;
        int y = wa.Top + (wa.Height - h) / 2;
        return new Rectangle(x, y, w, h);
    }

    private void ApplyWindowPlacement(bool focus)
    {
        if (appHwnd == IntPtr.Zero || !IsWindow(appHwnd)) return;
        Rectangle r = isDetached ? GetDetachedRect() : GetAttachedRect();
        IntPtr zOrder = (isAlwaysOnTop || !isDetached) ? HWND_TOPMOST : HWND_NOTOPMOST;
        ShowWindow(appHwnd, SW_RESTORE);
        SetWindowPos(appHwnd, zOrder, r.X, r.Y, r.Width, r.Height, SWP_SHOWWINDOW);
        if (focus)
        {
            SetForegroundWindow(appHwnd);
        }
        isWindowVisible = true;
        lastShowTime = DateTime.UtcNow;
        UpdateMenuLabels();
    }

    private void EnsureAndShow(bool detached)
    {
        isDetached = detached;
        if (appHwnd == IntPtr.Zero || !IsWindow(appHwnd))
        {
            if (!LaunchBrowserWindow()) return;
        }
        ApplyWindowPlacement(true);
    }

    private void HideWindow()
    {
        if (appHwnd != IntPtr.Zero && IsWindow(appHwnd))
        {
            SaveCurrentDetachedRect();
            ShowWindow(appHwnd, SW_HIDE);
        }
        isWindowVisible = false;
    }

    private void SaveCurrentDetachedRect()
    {
        if (!isDetached || appHwnd == IntPtr.Zero || !IsWindow(appHwnd) || !IsWindowVisible(appHwnd)) return;
        RECT rc;
        if (GetWindowRect(appHwnd, out rc))
        {
            int w = rc.Right - rc.Left;
            int h = rc.Bottom - rc.Top;
            if (w > 260 && h > 300)
            {
                savedDetachedRect = new Rectangle(rc.Left, rc.Top, w, h);
            }
        }
    }

    private void ToggleVisible()
    {
        if (appHwnd != IntPtr.Zero && IsWindow(appHwnd) && IsWindowVisible(appHwnd))
        {
            HideWindow();
        }
        else
        {
            EnsureAndShow(isDetached);
        }
    }

    private void ToggleMode()
    {
        if (isDetached)
        {
            SaveCurrentDetachedRect();
            isDetached = false;
        }
        else
        {
            isDetached = true;
        }
        EnsureAndShow(isDetached);
    }

    private void ToggleFloat()
    {
        isAlwaysOnTop = !isAlwaysOnTop;
        if (appHwnd != IntPtr.Zero && IsWindow(appHwnd) && IsWindowVisible(appHwnd))
        {
            IntPtr zOrder = (isAlwaysOnTop || !isDetached) ? HWND_TOPMOST : HWND_NOTOPMOST;
            SetWindowPos(appHwnd, zOrder, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        }
        UpdateMenuLabels();
    }

    private void UpdateMenuLabels()
    {
        modeMenuItem.Text = isDetached ? "\u5438\u9644\u56de\u53f3\u4e0b\u89d2\u6258\u76d8" : "\u5f39\u51fa\u4e3a\u72ec\u7acb\u7a97\u53e3";
        floatMenuItem.Checked = isAlwaysOnTop;
    }

    private void WatchWindowState()
    {
        if (appHwnd == IntPtr.Zero) return;
        if (!IsWindow(appHwnd))
        {
            appHwnd = IntPtr.Zero;
            isWindowVisible = false;
            return;
        }
        if (isDetached && IsWindowVisible(appHwnd))
        {
            SaveCurrentDetachedRect();
        }
        if (!isDetached && !isAlwaysOnTop && isWindowVisible && IsWindowVisible(appHwnd))
        {
            if ((DateTime.UtcNow - lastShowTime).TotalMilliseconds > 650)
            {
                IntPtr fg = GetForegroundWindow();
                if (fg != IntPtr.Zero && fg != appHwnd)
                {
                    HideWindow();
                }
            }
        }
    }

    private string StateJson()
    {
        return "{\"detached\":" + (isDetached ? "true" : "false") + ",\"alwaysOnTop\":" + (isAlwaysOnTop ? "true" : "false") + "}";
    }

    private void StartBridgeServer()
    {
        try
        {
            bridgeListener = new TcpListener(IPAddress.Loopback, 18765);
            bridgeListener.Start();
            bridgeThread = new Thread(BridgeLoop);
            bridgeThread.IsBackground = true;
            bridgeThread.Start();
        }
        catch { }
    }

    private void BridgeLoop()
    {
        while (running)
        {
            try
            {
                TcpClient client = bridgeListener.AcceptTcpClient();
                ThreadPool.QueueUserWorkItem(delegate { HandleBridgeClient(client); });
            }
            catch
            {
                if (!running) break;
                Thread.Sleep(100);
            }
        }
    }

    private void HandleBridgeClient(TcpClient client)
    {
        try
        {
            using (client)
            using (NetworkStream ns = client.GetStream())
            {
                ns.ReadTimeout = 1000;
                byte[] buf = new byte[2048];
                int read = ns.Read(buf, 0, buf.Length);
                if (read <= 0) return;
                string req = Encoding.UTF8.GetString(buf, 0, read);
                string firstLine = req.Split('\n')[0].Trim();
                string[] parts = firstLine.Split(' ');
                string method = parts.Length > 0 ? parts[0] : "GET";
                string path = parts.Length > 1 ? parts[1] : "/";

                string body = "";
                if (method != "OPTIONS")
                {
                    if (path.IndexOf("action=toggleMode", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        InvokeSync(delegate { ToggleMode(); });
                    }
                    else if (path.IndexOf("action=toggleFloat", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        InvokeSync(delegate { ToggleFloat(); });
                    }
                    else if (path.IndexOf("action=show", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        InvokeSync(delegate { EnsureAndShow(isDetached); });
                    }
                    body = StateJson();
                }

                byte[] bodyBytes = Encoding.UTF8.GetBytes(body);
                string header =
                    "HTTP/1.1 200 OK\r\n" +
                    "Content-Type: application/json\r\n" +
                    "Access-Control-Allow-Origin: *\r\n" +
                    "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n" +
                    "Access-Control-Allow-Headers: *\r\n" +
                    "Content-Length: " + bodyBytes.Length + "\r\n" +
                    "Connection: close\r\n\r\n";
                byte[] headBytes = Encoding.UTF8.GetBytes(header);
                ns.Write(headBytes, 0, headBytes.Length);
                if (bodyBytes.Length > 0) ns.Write(bodyBytes, 0, bodyBytes.Length);
            }
        }
        catch { }
    }

    private void InvokeSync(Action act)
    {
        if (invoker.IsDisposed) return;
        try { invoker.Invoke(act); } catch { }
    }

    private void QuitApp()
    {
        running = false;
        try { if (bridgeListener != null) bridgeListener.Stop(); } catch { }
        try { watchTimer.Stop(); } catch { }
        try { hotkeyWindow.Dispose(); } catch { }
        if (appHwnd != IntPtr.Zero && IsWindow(appHwnd))
        {
            // WM_CLOSE = 0x0010
            PostMessage(appHwnd, 0x0010, IntPtr.Zero, IntPtr.Zero);
        }
        trayIcon.Visible = false;
        trayIcon.Dispose();
        ExitThread();
    }
}
'@

$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, "Local\GlassBoardWinTraySingleton", [ref]$createdNew)
if (-not $createdNew) {
    try {
        Invoke-WebRequest -Uri "http://127.0.0.1:18765/cmd?action=show" -Method Post -TimeoutSec 2 -UseBasicParsing | Out-Null
    } catch {}
    exit 0
}

Add-Type -TypeDefinition $csharp -ReferencedAssemblies System.Windows.Forms, System.Drawing, System.Core

[System.Windows.Forms.Application]::EnableVisualStyles()
$ctx = New-Object GlassBoardWinHost($targetUrl)
[System.Windows.Forms.Application]::Run($ctx)
$mutex.ReleaseMutex()
