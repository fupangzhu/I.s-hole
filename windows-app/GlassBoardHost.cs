using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

public sealed class GlassBoardWinHost : ApplicationContext
{
    private const string ProfileFolder = @"GlassBoard\WebView2Profile";
    private Uri boardUri;
    private DateTime retryAfter = DateTime.MaxValue;
    private string boardScriptId;
    private readonly GlassWindow window;
    private readonly WebView2 web;
    private readonly Label status;
    private readonly NotifyIcon trayIcon;
    private readonly Icon icon;
    private readonly Icon launcherIcon;
    private readonly HotkeyWindow hotkeyWindow;
    private readonly ToolStripMenuItem modeItem;
    private readonly ToolStripMenuItem topItem;
    private readonly System.Windows.Forms.Timer watchTimer;
    private readonly EventWaitHandle showSignal;
    private readonly Func<string, string, string, IWin32Window, Uri> hostCommand;
    private readonly Func<string> roleProvider;
    private readonly string boardScript;
    private readonly string boardFrameCss;
    private Rectangle detachedBounds;
    private DateTime shownAt;
    private bool detached;
    private bool alwaysOnTop;
    private bool quitting;

    [DllImport("user32.dll")]
    private static extern bool SetProcessDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    private static extern bool DestroyIcon(IntPtr handle);

    public static void EnableDpiAwareness()
    {
        try { SetProcessDpiAwarenessContext(new IntPtr(-4)); }
        catch (EntryPointNotFoundException) { }
    }

    public GlassBoardWinHost(Uri uri, string css, string script, EventWaitHandle showSignal,
        string launcherIconPath, string previewPage, Func<IWin32Window, Uri> configure,
        Func<string, string, string, IWin32Window, Uri> hostCommand = null, Func<string> roleProvider = null)
    {
        boardUri = NativeBoardUri(uri);
        this.showSignal = showSignal;
        this.hostCommand = hostCommand;
        this.roleProvider = roleProvider;
        this.boardScript = script;
        bool isPreview = !string.IsNullOrEmpty(previewPage);
        detached = isPreview;

        if (File.Exists(launcherIconPath))
        {
            icon = new Icon(launcherIconPath, SystemInformation.SmallIconSize);
            launcherIcon = new Icon(launcherIconPath, new Size(48, 48));
        }
        else
        {
            icon = CreateGlassIcon();
        }
        window = new GlassWindow { Icon = launcherIcon ?? icon };
        if (isPreview) window.Text += " · 原生预览";
        string frameCss = ":root{--glassboard-top-radius:" + GlassWindow.TopCornerRadius +
            "px;--glassboard-top-rise:" + GlassWindow.TopCornerRise +
            "px;--glassboard-bottom-radius:" + GlassWindow.BottomCornerRadius + "px;}\n" + css;
        this.boardFrameCss = frameCss;
        status = new Label
        {
            Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleCenter,
            ForeColor = Color.White, BackColor = Color.FromArgb(51, 54, 58),
            Visible = false
        };
        web = new WebView2 { Dock = DockStyle.Fill, DefaultBackgroundColor = Color.Transparent };
        window.Controls.Add(web);
        window.Controls.Add(status);
        window.FormClosing += delegate(object sender, FormClosingEventArgs e)
        {
            if (isPreview || quitting || e.CloseReason != CloseReason.UserClosing) return;
            e.Cancel = true;
            HideBoard();
        };
        if (isPreview) window.FormClosed += delegate { ExitThread(); };
        window.Shown += async delegate
        {
            try
            {
                string profile = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                    isPreview ? @"GlassBoard\WebView2PreviewProfile" : ProfileFolder);
                CoreWebView2Environment environment = await CoreWebView2Environment.CreateAsync(null, profile);
                await web.EnsureCoreWebView2Async(environment);
                var core = web.CoreWebView2;
                core.Settings.AreDevToolsEnabled = false;
                core.Settings.AreHostObjectsAllowed = false;
                if (isPreview) ConfigurePreviewPage(core, environment, previewPage);
                core.NavigationStarting += delegate(object source, CoreWebView2NavigationStartingEventArgs e)
                {
                    if (IsBoardOrigin(e.Uri)) return;
                    e.Cancel = true;
                    if (!isPreview) OpenExternal(e.Uri);
                };
                core.NewWindowRequested += delegate(object source, CoreWebView2NewWindowRequestedEventArgs e)
                {
                    e.Handled = true;
                    if (!isPreview) OpenExternal(e.Uri);
                };
                core.WebMessageReceived += ReceiveWindowCommand;
                core.NavigationCompleted += delegate(object source, CoreWebView2NavigationCompletedEventArgs e)
                {
                    if (e.WebErrorStatus == CoreWebView2WebErrorStatus.OperationCanceled) return;
                    if (e.IsSuccess)
                    {
                        retryAfter = DateTime.MaxValue;
                        status.Hide();
                        window.Invalidate(true);
                        return;
                    }
                    if (!isPreview) retryAfter = DateTime.UtcNow.AddSeconds(5);
                    ShowStatus(isPreview ? "无法加载原生预览。点击重试。"
                        : "主机暂时离线，正在自动重连。\n点击立即重试，或从托盘打开连接设置。", true);
                };
                await InstallBoardScript(script, frameCss);
                NavigateToBoard();
            }
            catch (Exception ex)
            {
                Debug.WriteLine(ex);
                ShowStatus(ex is WebView2RuntimeNotFoundException
                    ? "需要 Microsoft Edge WebView2 Runtime。"
                    : "I’s hole 窗口启动失败。请用 Debug 启动器查看详情。", false);
                Console.Error.WriteLine(ex.GetType().Name + ": WebView2 initialization failed.");
            }
        };
        status.Click += delegate
        {
            if (status.Cursor != Cursors.Hand || web.CoreWebView2 == null) return;
            NavigateToBoard();
        };

        var menu = new ContextMenuStrip();
        menu.Items.Add(isPreview ? "显示 / 隐藏预览" : "显示 / 隐藏 (Alt+G)",
            null, delegate { ToggleVisible(); });
        modeItem = new ToolStripMenuItem();
        modeItem.Click += delegate { ToggleMode(); };
        menu.Items.Add(modeItem);
        topItem = new ToolStripMenuItem("始终悬浮置顶");
        topItem.Click += delegate { ToggleTop(); };
        menu.Items.Add(topItem);
        menu.Items.Add(new ToolStripSeparator());
        if (!isPreview)
        {
            menu.Items.Add("连接设置…", null, async delegate
            {
                ShowBoard(false);
                Uri next = configure(window);
                await ApplyNextBoardUri(next);
            });
            menu.Items.Add("在浏览器打开", null, delegate
            {
                var browserUri = new UriBuilder(boardUri);
                var browserQuery = System.Web.HttpUtility.ParseQueryString(browserUri.Query);
                browserQuery.Remove("native");
                browserUri.Query = browserQuery.ToString();
                OpenExternal(browserUri.Uri.AbsoluteUri);
            });
            menu.Items.Add(new ToolStripSeparator());
        }
        menu.Items.Add("退出 I’s hole", null, delegate { ExitThread(); });
        trayIcon = new NotifyIcon
        {
            Icon = icon, Text = isPreview ? "I’s hole · 原生预览" : "I’s hole (Alt+G)",
            ContextMenuStrip = menu, Visible = true
        };
        trayIcon.MouseClick += delegate(object sender, MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left) ToggleVisible();
        };
        if (!isPreview) hotkeyWindow = new HotkeyWindow(ToggleVisible);
        watchTimer = new System.Windows.Forms.Timer { Interval = 220 };
        watchTimer.Tick += delegate { WatchWindow(); };
        watchTimer.Start();
        ShowBoard(true);
    }

    private async Task InstallBoardScript(string script, string frameCss)
    {
        var core = web.CoreWebView2;
        string nextScriptId = await core.AddScriptToExecuteOnDocumentCreatedAsync(
            "(function(boardOrigin, glassCss, acrylic) {" + script + "\n})(" +
            JsString(boardUri.GetLeftPart(UriPartial.Authority)) + "," + JsString(frameCss) + "," +
            (window.HasAcrylic ? "true" : "false") + ");");
        if (boardScriptId != null) core.RemoveScriptToExecuteOnDocumentCreated(boardScriptId);
        boardScriptId = nextScriptId;
    }

    private static Uri NativeBoardUri(Uri uri)
    {
        var url = new UriBuilder(uri);
        var query = System.Web.HttpUtility.ParseQueryString(url.Query);
        query["native"] = "win";
        url.Query = query.ToString();
        return url.Uri;
    }

    private void NavigateToBoard()
    {
        retryAfter = DateTime.MaxValue;
        if (web.CoreWebView2 == null) return;
        ShowStatus("正在连接 I’s hole…", false);
        web.CoreWebView2.Navigate(boardUri.AbsoluteUri);
    }

    private void ConfigurePreviewPage(CoreWebView2 core, CoreWebView2Environment environment, string html)
    {
        byte[] page = Encoding.UTF8.GetBytes(html);
        byte[] missing = Encoding.UTF8.GetBytes("Not found");
        core.AddWebResourceRequestedFilter(boardUri.GetLeftPart(UriPartial.Authority) + "/*",
            CoreWebView2WebResourceContext.All, CoreWebView2WebResourceRequestSourceKinds.All);
        core.WebResourceRequested += delegate(object sender, CoreWebView2WebResourceRequestedEventArgs e)
        {
            bool isMainDocument = e.Request.Method == "GET" && new Uri(e.Request.Uri).AbsolutePath == "/";
            e.Response = environment.CreateWebResourceResponse(
                new MemoryStream(isMainDocument ? page : missing, false),
                isMainDocument ? 200 : 404, isMainDocument ? "OK" : "Not Found",
                isMainDocument ? "Content-Type: text/html; charset=utf-8" : "Content-Type: text/plain; charset=utf-8");
        };
    }

    private bool IsBoardOrigin(string address)
    {
        Uri uri;
        return Uri.TryCreate(address, UriKind.Absolute, out uri) &&
            string.Equals(uri.GetLeftPart(UriPartial.Authority), boardUri.GetLeftPart(UriPartial.Authority),
                StringComparison.OrdinalIgnoreCase);
    }

    private static string JsString(string value)
    {
        return "\"" + System.Web.HttpUtility.JavaScriptStringEncode(value) + "\"";
    }

    private static void OpenExternal(string address)
    {
        Uri uri;
        if (!Uri.TryCreate(address, UriKind.Absolute, out uri) || (uri.Scheme != "http" && uri.Scheme != "https")) return;
        try { Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true }); }
        catch (System.ComponentModel.Win32Exception) { }
    }

    private void ShowStatus(string message, bool retryable)
    {
        status.Text = message;
        status.Cursor = retryable ? Cursors.Hand : Cursors.Default;
        status.Show();
        status.BringToFront();
    }

    private async Task ApplyNextBoardUri(Uri next)
    {
        if (next == null) return;
        Uri previous = boardUri;
        boardUri = NativeBoardUri(next);
        try
        {
            if (web.CoreWebView2 != null && !IsBoardOrigin(previous.AbsoluteUri))
                await InstallBoardScript(boardScript, boardFrameCss);
            NavigateToBoard();
        }
        catch (Exception ex) { ShowStatus(ex.Message, false); }
    }

    private async void ReceiveWindowCommand(object sender, CoreWebView2WebMessageReceivedEventArgs e)
    {
        if (!IsBoardOrigin(e.Source)) return;
        string message;
        try { message = e.TryGetWebMessageAsString(); }
        catch (ArgumentException) { return; }
        if (message == "drag-end")
        {
            window.EndDrag();
            return;
        }
        string[] command = message.Split(':');
        int hit;
        if (command.Length == 2 && command[0] == "drag-start")
        {
            if (detached && int.TryParse(command[1], out hit) && (hit == 2 || (hit >= 10 && hit <= 17)))
                window.BeginDrag(hit);
            return;
        }
        int x, y;
        if (command.Length == 3 && command[0] == "drag")
        {
            if (detached && int.TryParse(command[1], out x) && int.TryParse(command[2], out y) &&
                x >= -10000 && x <= 10000 && y >= -10000 && y <= 10000)
                window.DragBy(x, y);
            return;
        }
        int request;
        if (command.Length < 2 || !int.TryParse(command[1], out request)) return;
        switch (command[0])
        {
            case "toggleMode": ToggleMode(); break;
            case "toggleFloat": ToggleTop(); break;
            case "state": break;
            case "openSettings":
            case "switchHost":
            case "takeoverHost":
                if (hostCommand != null)
                {
                    string arg1 = command.Length >= 3 ? Uri.UnescapeDataString(command[2]) : "";
                    string arg2 = command.Length >= 4 ? Uri.UnescapeDataString(command[3]) : "";
                    try
                    {
                        Uri next = hostCommand(command[0], arg1, arg2, window);
                        web.CoreWebView2.PostWebMessageAsJson("{\"id\":" + request + ",\"state\":" + StateJson() + "}");
                        await ApplyNextBoardUri(next);
                        return;
                    }
                    catch (Exception ex)
                    {
                        MessageBox.Show(window, ex.Message, "I’s hole", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    }
                }
                break;
            default: return;
        }
        web.CoreWebView2.PostWebMessageAsJson("{\"id\":" + request + ",\"state\":" + StateJson() + "}");
    }

    private string StateJson()
    {
        string role = roleProvider != null ? roleProvider() : "";
        return "{\"detached\":" + (detached ? "true" : "false") +
            ",\"alwaysOnTop\":" + (alwaysOnTop ? "true" : "false") +
            (string.IsNullOrEmpty(role) ? "" : ",\"role\":" + JsString(role)) + "}";
    }

    private void SyncWindowState()
    {
        modeItem.Text = detached ? "吸附回右下角托盘" : "弹出为独立窗口";
        topItem.Checked = alwaysOnTop;
        window.TopMost = alwaysOnTop || !detached;
        if (web.CoreWebView2 != null && IsBoardOrigin(web.CoreWebView2.Source))
            web.CoreWebView2.PostWebMessageAsJson("{\"state\":" + StateJson() + "}");
    }

    private Rectangle BoardBounds()
    {
        if (detached && !detachedBounds.IsEmpty) return detachedBounds;
        Rectangle area = Screen.PrimaryScreen.WorkingArea;
        float scale = window.DpiScale;
        int width = (int)((detached ? 460 : 430) * scale);
        int height = Math.Min((int)((detached ? 700 : 650) * scale), area.Height - 24);
        int x = area.Right - width - (detached ? 48 : 12);
        int y = detached ? area.Top + (area.Height - height) / 2 : area.Bottom - height - 12;
        return new Rectangle(x, y, width, height);
    }

    private void ShowBoard(bool place)
    {
        if (place || !window.Visible) window.Bounds = BoardBounds();
        SyncWindowState();
        shownAt = DateTime.UtcNow;
        window.Show();
        window.Activate();
    }

    private void HideBoard()
    {
        if (detached) detachedBounds = window.Bounds;
        window.Hide();
    }

    private void ToggleVisible()
    {
        if (window.Visible) HideBoard();
        else ShowBoard(true);
    }

    private void ToggleMode()
    {
        if (detached && window.Visible) detachedBounds = window.Bounds;
        detached = !detached;
        ShowBoard(true);
    }

    private void ToggleTop()
    {
        alwaysOnTop = !alwaysOnTop;
        SyncWindowState();
    }

    private void WatchWindow()
    {
        if (DateTime.UtcNow >= retryAfter) NavigateToBoard();
        if (showSignal.WaitOne(0)) ShowBoard(false);
        if (detached || alwaysOnTop || !window.Visible || (DateTime.UtcNow - shownAt).TotalMilliseconds <= 650) return;
        IntPtr foreground = GetForegroundWindow();
        if (foreground == IntPtr.Zero || foreground == window.Handle || trayIcon.ContextMenuStrip.Visible) return;
        // Keep the board open while one of its own dialogs (including file pickers) is active.
        if (GlassWindow.BelongsTo(foreground, window.Handle)) return;
        HideBoard();
    }

    protected override void ExitThreadCore()
    {
        if (quitting) return;
        quitting = true;
        watchTimer.Dispose();
        if (hotkeyWindow != null) hotkeyWindow.Dispose();
        trayIcon.Visible = false;
        trayIcon.ContextMenuStrip.Dispose();
        trayIcon.Dispose();
        window.Dispose();
        if (launcherIcon != null) launcherIcon.Dispose();
        icon.Dispose();
        base.ExitThreadCore();
    }

    private static Icon CreateGlassIcon()
    {
        using (var bitmap = new Bitmap(32, 32))
        using (Graphics graphics = Graphics.FromImage(bitmap))
        {
            graphics.SmoothingMode = SmoothingMode.AntiAlias;
            using (var shell = new LinearGradientBrush(new Rectangle(2, 2, 28, 28),
                Color.FromArgb(56, 189, 248), Color.FromArgb(99, 102, 241), 45f))
            using (var reflection = new SolidBrush(Color.FromArgb(80, Color.White)))
            using (var bars = new Pen(Color.FromArgb(235, Color.White), 2.5f))
            using (var dot = new SolidBrush(Color.FromArgb(52, 211, 153)))
            using (GraphicsPath outer = RoundedRect(2, 28, 8))
            using (GraphicsPath inner = RoundedRect(6, 20, 5))
            {
                bars.StartCap = bars.EndCap = LineCap.Round;
                graphics.FillPath(shell, outer);
                graphics.FillPath(reflection, inner);
                graphics.DrawLine(bars, 10, 12, 22, 12);
                graphics.DrawLine(bars, 10, 17, 18, 17);
                graphics.FillEllipse(dot, 18, 18, 7, 7);
            }
            IntPtr handle = bitmap.GetHicon();
            try { return (Icon)Icon.FromHandle(handle).Clone(); }
            finally { DestroyIcon(handle); }
        }
    }

    private static GraphicsPath RoundedRect(int start, int size, int radius)
    {
        var path = new GraphicsPath();
        int diameter = radius * 2;
        int far = start + size - diameter;
        path.AddArc(start, start, diameter, diameter, 180, 90);
        path.AddArc(far, start, diameter, diameter, 270, 90);
        path.AddArc(far, far, diameter, diameter, 0, 90);
        path.AddArc(start, far, diameter, diameter, 90, 90);
        path.CloseFigure();
        return path;
    }

    private sealed class HotkeyWindow : NativeWindow, IDisposable
    {
        [DllImport("user32.dll")]
        private static extern bool RegisterHotKey(IntPtr hwnd, int id, uint modifiers, uint key);
        [DllImport("user32.dll")]
        private static extern bool UnregisterHotKey(IntPtr hwnd, int id);
        private readonly Action onHotkey;

        public HotkeyWindow(Action callback)
        {
            onHotkey = callback;
            CreateHandle(new CreateParams());
            RegisterHotKey(Handle, 1, 0x4001, 0x47); // MOD_ALT | MOD_NOREPEAT, G
        }

        protected override void WndProc(ref Message message)
        {
            if (message.Msg == 0x0312 && message.WParam.ToInt32() == 1) onHotkey();
            else base.WndProc(ref message);
        }

        public void Dispose()
        {
            UnregisterHotKey(Handle, 1);
            DestroyHandle();
        }
    }
}

internal sealed class GlassWindow : Form
{
    // The 16px toolbar circles are inset 14px from the sides and 12px from the top.
    internal const int TopCornerRadius = 30;
    internal const int TopCornerRise = 28;
    // The 24px composer corners are inset 14px on both axes.
    internal const int BottomCornerRadius = 38;
    private const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
    private const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
    private const int DWMWA_BORDER_COLOR = 34;
    private const int DWMWA_COLOR_NONE = -2;
    private const int DWMWCP_DONOTROUND = 1;
    private const int WS_EX_NOREDIRECTIONBITMAP = 0x00200000;

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);
    [DllImport("user32.dll")]
    private static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll")]
    private static extern int SetWindowRgn(IntPtr hwnd, IntPtr region, bool redraw);
    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateRoundRectRgn(int left, int top, int right, int bottom, int width, int height);
    [DllImport("gdi32.dll")]
    private static extern int CombineRgn(IntPtr destination, IntPtr first, IntPtr second, int operation);
    [DllImport("gdi32.dll")]
    private static extern bool DeleteObject(IntPtr handle);

    private GlassBoardBackdrop backdrop;
    private bool useComposition = !SystemInformation.HighContrast;
    public bool HasAcrylic { get { return backdrop != null; } }
    private Rectangle dragBounds;
    private int dragHit;
    private float dragScale;
    public float DpiScale
    {
        get
        {
            try
            {
                uint dpi = GetDpiForWindow(Handle);
                return dpi == 0 ? 1f : dpi / 96f;
            }
            catch (EntryPointNotFoundException) { return 1f; }
        }
    }

    public GlassWindow()
    {
        Text = "I’s hole";
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        BackColor = Color.Black;
        if (useComposition)
        {
            // Initialize before WebView2 creates its child windows so fallback can recreate the host safely.
            var initialHandle = Handle;
            if (!HasAcrylic)
            {
                useComposition = false;
                RecreateHandle();
            }
        }
    }

    protected override CreateParams CreateParams
    {
        get
        {
            CreateParams parameters = base.CreateParams;
            if (useComposition) parameters.ExStyle |= WS_EX_NOREDIRECTIONBITMAP;
            return parameters;
        }
    }

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        float scale = DpiScale;
        MinimumSize = new Size((int)(360 * scale), (int)(330 * scale));
        object light = Microsoft.Win32.Registry.GetValue(
            @"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize",
            "AppsUseLightTheme", 1);
        bool dark = light is int && (int)light == 0;
        SetAttribute(DWMWA_USE_IMMERSIVE_DARK_MODE, dark ? 1 : 0);
        SetAttribute(DWMWA_WINDOW_CORNER_PREFERENCE, DWMWCP_DONOTROUND);
        SetAttribute(DWMWA_BORDER_COLOR, DWMWA_COLOR_NONE);
        if (useComposition)
        {
            try { backdrop = new GlassBoardBackdrop(Handle); }
            catch (Exception ex)
            {
                Debug.WriteLine(ex);
                Console.Error.WriteLine("Could not create the GlassBoard compositor: " + ex.Message);
            }
        }
        if (!HasAcrylic) BackColor = Color.FromArgb(48, 50, 54);
        ApplyWindowCorners();
    }

    protected override void OnHandleDestroyed(EventArgs e)
    {
        if (backdrop != null)
        {
            backdrop.Dispose();
            backdrop = null;
        }
        base.OnHandleDestroyed(e);
    }

    protected override void OnSizeChanged(EventArgs e)
    {
        base.OnSizeChanged(e);
        ApplyWindowCorners();
    }

    protected override void OnDpiChanged(DpiChangedEventArgs e)
    {
        base.OnDpiChanged(e);
        ApplyWindowCorners();
    }

    private void ApplyWindowCorners()
    {
        if (!IsHandleCreated || Width <= 0 || Height <= 0) return;
        float scale = DpiScale;
        int maxRadius = Math.Min(Width, Height) / 2;
        int topRadius = Math.Min(maxRadius, (int)Math.Round(TopCornerRadius * scale));
        int topRise = Math.Min(maxRadius, (int)Math.Round(TopCornerRise * scale));
        int bottomRadius = Math.Min(maxRadius, (int)Math.Round(BottomCornerRadius * scale));
        if (useComposition)
        {
            // Let the compositor antialias the edge instead of clipping it to a binary GDI region.
            if (backdrop != null) backdrop.Resize(Width, Height, topRadius, topRise, bottomRadius);
            return;
        }
        int middle = Height / 2;

        // Overlap the straight portions of two rounded regions to join the two corner radii.
        IntPtr top = CreateRoundRectRgn(0, 0, Width, middle + topRise, 2 * topRadius, 2 * topRise);
        IntPtr bottom = CreateRoundRectRgn(0, middle - bottomRadius, Width, Height, 2 * bottomRadius, 2 * bottomRadius);
        const int union = 2;
        bool transferred = top != IntPtr.Zero && bottom != IntPtr.Zero &&
            CombineRgn(top, top, bottom, union) != 0 &&
            SetWindowRgn(Handle, top, Visible) != 0;
        if (bottom != IntPtr.Zero) DeleteObject(bottom);
        if (top != IntPtr.Zero && !transferred) DeleteObject(top);
    }

    private int SetAttribute(int attribute, int value)
    {
        return DwmSetWindowAttribute(Handle, attribute, ref value, sizeof(int));
    }

    public void BeginDrag(int hit)
    {
        dragBounds = Bounds;
        dragHit = hit;
        dragScale = DpiScale;
    }

    public void DragBy(int horizontal, int vertical)
    {
        if (dragHit == 0) return;
        int x = (int)Math.Round(horizontal * dragScale);
        int y = (int)Math.Round(vertical * dragScale);
        Rectangle next = dragBounds;
        if (dragHit == 2)
        {
            next.Offset(x, y);
            Rectangle area = Screen.FromRectangle(next).WorkingArea;
            next.X = Math.Max(area.Left - next.Width + 64, Math.Min(next.X, area.Right - 64));
            next.Y = Math.Max(area.Top, Math.Min(next.Y, area.Bottom - 48));
            Bounds = next;
            return;
        }

        int left = next.Left, right = next.Right, top = next.Top, bottom = next.Bottom;
        if (dragHit == 10 || dragHit == 13 || dragHit == 16) left = Math.Min(left + x, right - MinimumSize.Width);
        if (dragHit == 11 || dragHit == 14 || dragHit == 17) right = Math.Max(right + x, left + MinimumSize.Width);
        if (dragHit == 12 || dragHit == 13 || dragHit == 14) top = Math.Min(top + y, bottom - MinimumSize.Height);
        if (dragHit == 15 || dragHit == 16 || dragHit == 17) bottom = Math.Max(bottom + y, top + MinimumSize.Height);
        Bounds = Rectangle.FromLTRB(left, top, right, bottom);
    }

    public void EndDrag() { dragHit = 0; }

    public static bool BelongsTo(IntPtr candidate, IntPtr owner)
    {
        return GetAncestor(candidate, 3) == GetAncestor(owner, 3);
    }
}
