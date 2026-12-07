using System;
using System.Numerics;
using System.Runtime.InteropServices;
using Windows.System;
using Windows.UI.Composition;
using Windows.UI.Composition.Desktop;

public sealed class GlassBoardBackdrop : IDisposable
{
    private const int DWMWA_USE_HOSTBACKDROPBRUSH = 17;
    private const int DQTYPE_THREAD_CURRENT = 2;

    [ThreadStatic]
    private static object dispatcherController;
    private readonly Compositor compositor;
    private readonly DesktopWindowTarget target;
    private readonly ContainerVisual root;
    private readonly CompositionBackdropBrush brush;
    private readonly SpriteVisual top;
    private readonly SpriteVisual bottom;
    private readonly CompositionRoundedRectangleGeometry topGeometry;
    private readonly CompositionRoundedRectangleGeometry bottomGeometry;
    private readonly CompositionGeometricClip topClip;
    private readonly CompositionGeometricClip bottomClip;

    [StructLayout(LayoutKind.Sequential)]
    private struct DispatcherQueueOptions { public int Size, ThreadType, ApartmentType; }

    [DllImport("coremessaging.dll")]
    private static extern int CreateDispatcherQueueController(DispatcherQueueOptions options,
        [MarshalAs(UnmanagedType.IUnknown)] out object controller);

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);

    [ComImport]
    [Guid("29E691FA-4567-4DCA-B319-D0F207EB6807")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ICompositorDesktopInterop
    {
        DesktopWindowTarget CreateDesktopWindowTarget(IntPtr window, [MarshalAs(UnmanagedType.Bool)] bool topmost);
    }

    public GlassBoardBackdrop(IntPtr handle)
    {
        int enable = 1;
        Marshal.ThrowExceptionForHR(DwmSetWindowAttribute(handle, DWMWA_USE_HOSTBACKDROPBRUSH, ref enable, sizeof(int)));
        if (DispatcherQueue.GetForCurrentThread() == null)
        {
            var options = new DispatcherQueueOptions
            {
                Size = Marshal.SizeOf(typeof(DispatcherQueueOptions)),
                ThreadType = DQTYPE_THREAD_CURRENT
            };
            Marshal.ThrowExceptionForHR(CreateDispatcherQueueController(options, out dispatcherController));
        }

        compositor = new Compositor();
        target = ((ICompositorDesktopInterop)(object)compositor).CreateDesktopWindowTarget(handle, false);
        root = compositor.CreateContainerVisual();
        brush = compositor.CreateHostBackdropBrush();
        top = compositor.CreateSpriteVisual();
        bottom = compositor.CreateSpriteVisual();
        topGeometry = compositor.CreateRoundedRectangleGeometry();
        bottomGeometry = compositor.CreateRoundedRectangleGeometry();
        topClip = compositor.CreateGeometricClip(topGeometry);
        bottomClip = compositor.CreateGeometricClip(bottomGeometry);
        top.Brush = bottom.Brush = brush;
        top.Clip = topClip;
        bottom.Clip = bottomClip;
        root.Children.InsertAtTop(top);
        root.Children.InsertAtTop(bottom);
        target.Root = root;
    }

    public void Resize(int width, int height, int topRadius, int topRise, int bottomRadius)
    {
        int middle = height / 2;
        int lower = height - middle;
        root.Size = new Vector2(width, height);
        top.Size = new Vector2(width, middle);
        topGeometry.Size = new Vector2(width, middle + topRise);
        topGeometry.CornerRadius = new Vector2(topRadius, topRise);
        bottom.Offset = new Vector3(0, middle, 0);
        bottom.Size = new Vector2(width, lower);
        bottomGeometry.Offset = new Vector2(0, -bottomRadius);
        bottomGeometry.Size = new Vector2(width, lower + bottomRadius);
        bottomGeometry.CornerRadius = new Vector2(bottomRadius);
    }

    public void Dispose()
    {
        target.Root = null;
        top.Dispose();
        bottom.Dispose();
        topClip.Dispose();
        bottomClip.Dispose();
        topGeometry.Dispose();
        bottomGeometry.Dispose();
        brush.Dispose();
        root.Dispose();
        target.Dispose();
        compositor.Dispose();
    }
}
