using System;
using System.Diagnostics;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32;

namespace JingQiao
{
    internal sealed class TargetScreen : ITarget, ITargetFailure
    {
        private const string MonitorId = @"\\?\DISPLAY#HJW2131#";
        private static int generation, subscribed;
        private readonly object gate = new object();
        private readonly int session;
        private Rectangle bounds;
        private bool soleOutput;
        private string monitorPath;
        private string status = "尚未检测采集屏";
        private int checkedGeneration, lastCheck;
        private byte held;
        private bool pendingRelease;
        public byte Failure { get; private set; }
        public string LastFault { get; private set; }

        public static void EnableDpi()
        {
            try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return; }
            catch (EntryPointNotFoundException) { }
            try { if (SetProcessDpiAwareness(2) == 0) return; }
            catch (DllNotFoundException) { }
            catch (EntryPointNotFoundException) { }
            SetProcessDPIAware();
        }

        public TargetScreen()
        {
            using (Process process = Process.GetCurrentProcess()) session = process.SessionId;
            // Static handlers never capture an instance or perform input on the event thread.
            if (Interlocked.Exchange(ref subscribed, 1) == 0)
            {
                SystemEvents.DisplaySettingsChanged += delegate { Interlocked.Increment(ref generation); };
                SystemEvents.SessionSwitch += delegate { Interlocked.Increment(ref generation); };
            }
        }

        public string Description { get { lock (gate) return status; } }
        public int Width { get { lock (gate) return bounds.Width; } }
        public int Height { get { lock (gate) return bounds.Height; } }

        public static Point Map(Rectangle bounds, int x, int y)
        {
            if (x < 0 || x > 4095) throw new ArgumentOutOfRangeException("x");
            if (y < 0 || y > 4095) throw new ArgumentOutOfRangeException("y");
            if (bounds.Width < 1 || bounds.Height < 1 ||
                (long)bounds.X + bounds.Width - 1 > int.MaxValue ||
                (long)bounds.Y + bounds.Height - 1 > int.MaxValue)
                throw new ArgumentOutOfRangeException("bounds");
            return new Point(bounds.X + (int)(((long)x * (bounds.Width - 1) + 2047) / 4095),
                             bounds.Y + (int)(((long)y * (bounds.Height - 1) + 2047) / 4095));
        }

        private bool LocalDesktop()
        {
            if (GetSystemMetrics(0x1000) != 0 || WTSGetActiveConsoleSessionId() != (uint)session)
                return false;
            IntPtr desktop = OpenInputDesktop(0, false, 1); // DESKTOP_READOBJECTS
            if (desktop == IntPtr.Zero) return false;
            try
            {
                var name = new StringBuilder(64);
                uint needed;
                return GetUserObjectInformationW(desktop, 2, name, 128, out needed) &&
                       string.Equals(name.ToString(), "Default", StringComparison.OrdinalIgnoreCase);
            }
            finally { CloseDesktop(desktop); }
        }

        private bool Unlocked()
        {
            IntPtr info;
            uint size;
            if (!WTSQuerySessionInformationW(IntPtr.Zero, session, 25, out info, out size)) return false;
            try
            {
                // WTSINFOEXW.Data is an 8-byte aligned union, including on x86.
                return size >= 20 && Marshal.ReadInt32(info) == 1 &&
                    Marshal.ReadInt32(info, 8) == session && Marshal.ReadInt32(info, 12) == 0 &&
                    Marshal.ReadInt32(info, 16) == 1; // WTSActive, WTS_SESSIONSTATE_UNLOCK
            }
            finally { WTSFreeMemory(info); }
        }

        // Locate first validates the physical path, identity and absence of clones.
        // A closed laptop lid makes that same capture device the sole (primary) output.
        internal static bool AcceptMonitor(Rectangle expected, Rectangle actual, bool primary, bool soleOutput)
        {
            return expected.Width > 0 && expected.Height > 0 && expected == actual &&
                   (!primary || soleOutput);
        }

        private static bool TargetAt(Rectangle area, Point point, bool sole)
        {
            IntPtr monitor = MonitorFromPoint(point, 0);
            var info = new MonitorInfo { Size = (uint)Marshal.SizeOf(typeof(MonitorInfo)) };
            return monitor != IntPtr.Zero && GetMonitorInfoW(monitor, ref info) &&
                AcceptMonitor(area, Rectangle.FromLTRB(info.Left, info.Top, info.Right, info.Bottom),
                              (info.Flags & 1) != 0, sole && GetSystemMetrics(80) == 1); // SM_CMONITORS
        }

        private static bool Locate(out Rectangle area, out string path, out bool sole)
        {
            area = Rectangle.Empty;
            path = null;
            sole = false;
            const uint activePaths = 2;
            uint count, modes;
            if (GetDisplayConfigBufferSizes(activePaths, out count, out modes) != 0) return false;
            var paths = new DisplayPath[count];
            var data = new DisplayMode[modes];
            if (QueryDisplayConfig(activePaths, ref count, paths, ref modes, data, IntPtr.Zero) != 0)
                return false; // Includes a topology change between the two calls.

            int match = -1;
            for (int i = 0; i < count; ++i)
            {
                var target = paths[i].Target;
                var name = new TargetName {
                    Type = 2, Size = (uint)Marshal.SizeOf(typeof(TargetName)),
                    Adapter = target.Adapter, Id = target.Id
                };
                if (DisplayConfigGetDeviceInfo(ref name) != 0) return false;
                if (name.Path == null || !name.Path.StartsWith(MonitorId, StringComparison.OrdinalIgnoreCase))
                    continue;
                // Physical DVI, HDMI or external DisplayPort (including adapters).
                if (match >= 0 || target.Available == 0 ||
                    (target.Output != 4 && target.Output != 5 && target.Output != 10)) return false;
                match = i;
                path = name.Path;
            }
            if (match < 0) return false;
            var source = paths[match].Source;
            if (source.Mode >= modes) return false;
            for (int i = 0; i < count; ++i)
                if (i != match && paths[i].Source.Id == source.Id &&
                    paths[i].Source.Adapter.Equals(source.Adapter)) return false; // Cloned output
            var mode = data[source.Mode];
            if (mode.Type != 1 || mode.Id != source.Id || !mode.Adapter.Equals(source.Adapter) ||
                mode.Width < 1 || mode.Height < 1 || mode.Width > 65535 || mode.Height > 65535)
                return false;
            area = new Rectangle(mode.X, mode.Y, (int)mode.Width, (int)mode.Height);
            sole = count == 1;
            return TargetAt(area, area.Location, sole);
        }

        private bool Disable(string reason, byte code = 9)
        {
            Failure = code;
            LastFault = reason;
            Release();
            bounds = Rectangle.Empty;
            status = reason;
            return false;
        }

        public bool Refresh()
        {
            lock (gate)
            {
                int stamp = Thread.VolatileRead(ref generation);
                if (!LocalDesktop() || !Unlocked()) return Disable("请在 Windows 本机登录并解锁", 6);
                Rectangle area;
                string path;
                bool sole;
                if (!Locate(out area, out path, out sole) || stamp != Thread.VolatileRead(ref generation))
                    return Disable("请将 HJW2131 设为唯一屏幕或扩展副屏");
                if (!bounds.IsEmpty && (bounds != area || soleOutput != sole || checkedGeneration != stamp ||
                    !string.Equals(path, monitorPath, StringComparison.OrdinalIgnoreCase)))
                    return Disable("屏幕布局已更改，请重新接管");
                if (pendingRelease) Release();
                if (pendingRelease) return Disable("无法释放鼠标按键", 10);
                Failure = 0;
                bounds = area;
                soleOutput = sole;
                monitorPath = path;
                checkedGeneration = stamp;
                lastCheck = Environment.TickCount;
                status = (sole ? "单屏" : "扩展副屏") + " · HDMI TO USB · HJW2131 · " + area.Width + " × " + area.Height;
                return true;
            }
        }

        public bool Apply(int x, int y, byte buttons, int wheel)
        {
            lock (gate)
            {
                if (x < 0 || x > 4095 || y < 0 || y > 4095 || buttons > 7 || wheel < -127 || wheel > 127)
                    return Disable("鼠标数据无效");
                if (bounds.IsEmpty || pendingRelease || checkedGeneration != Thread.VolatileRead(ref generation) ||
                    unchecked((uint)(Environment.TickCount - lastCheck)) >= 1000 ||
                    (buttons & ~held) != 0 || wheel != 0)
                    if (!Refresh()) return false;
                if (!LocalDesktop()) return Disable("请在 Windows 本机登录并解锁", 6);

                Point target = Map(bounds, x, y), actual;
                if (!TargetAt(bounds, target, soleOutput)) return Disable("采集屏边界已发生变化");
                NativeRect clip;
                if (GetClipCursor(out clip) && !clip.Contains(target))
                    return Disable("Windows 当前限制了指针活动区域", 8);

                // QueryDisplayConfig gives physical desktop pixels. Always position
                // and verify in that coordinate space, even after a scale change.
                if (!SetPhysicalCursorPos(target.X, target.Y))
                    return Disable("Windows 拒绝定位 · " + Marshal.GetLastWin32Error(), 7);
                if (!GetPhysicalCursorPos(out actual))
                    return Disable("无法读取指针位置 · " + Marshal.GetLastWin32Error(), 11);
                // Some display/input drivers publish a move one scheduler turn late.
                // Only reread, never repeat an input or accept a neighbouring pixel.
                if (actual != target)
                {
                    Thread.Sleep(2);
                    if (!GetPhysicalCursorPos(out actual))
                        return Disable("无法复核指针位置 · " + Marshal.GetLastWin32Error(), 11);
                    if (actual != target)
                        return Disable("指针受限或被其他程序移动", 8);
                }
                if (!TargetAt(bounds, actual, soleOutput) || checkedGeneration != Thread.VolatileRead(ref generation))
                    return Disable("采集屏位置已变化");
                if (!LocalDesktop()) return Disable("本机输入桌面已更改", 6);
                if ((held != buttons || wheel != 0) && !Send(buttons, wheel))
                    return Disable("Windows 未接受鼠标操作", 10);
                Failure = 0;
                LastFault = null;
                return true;
            }
        }

        public void Release()
        {
            lock (gate)
                pendingRelease = held != 0 && (!LocalDesktop() || !Unlocked() || !Send(0, 0));
        }

        private bool Send(byte buttons, int wheel)
        {
            uint flags = wheel == 0 ? 0u : 0x0800u;
            for (int i = 0; i < 3; ++i)
            {
                int bit = 1 << i;
                if (((held ^ buttons) & bit) == 0) continue;
                bool down = (buttons & bit) != 0;
                if (down && GetAsyncKeyState(bit) < 0) return false; // Already held locally
                flags |= (down ? 2u : 4u) << (2 * i);
            }
            var input = new Input();
            input.Mouse.Flags = flags;
            input.Mouse.Data = unchecked((uint)(wheel * 120));
            if (SendInput(1, ref input, Marshal.SizeOf(typeof(Input))) != 1) return false;
            held = buttons;
            return true;
        }

        // Keep LUID aligned to four bytes within DISPLAYCONFIG_PATH_INFO.
        [StructLayout(LayoutKind.Sequential)]
        private struct Luid { public uint Low, High; }
        [StructLayout(LayoutKind.Sequential)]
        private struct SourceInfo { public Luid Adapter; public uint Id, Mode, Flags; }
        [StructLayout(LayoutKind.Sequential)]
        private struct TargetInfo
        {
            public Luid Adapter;
            public uint Id, Mode, Output, Rotation, Scaling, Numerator, Denominator, Scan, Available, Flags;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct DisplayPath { public SourceInfo Source; public TargetInfo Target; public uint Flags; }
        [StructLayout(LayoutKind.Sequential, Size = 64)]
        private struct DisplayMode
        {
            public uint Type, Id;
            public Luid Adapter;
            public uint Width, Height, PixelFormat;
            public int X, Y; // Only read the source-mode branch of the union.
        }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct TargetName
        {
            public uint Type, Size;
            public Luid Adapter;
            public uint Id, Flags, Technology;
            public ushort Manufacturer, Product;
            public uint Connector;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string Friendly;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Path;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct MonitorInfo
        {
            public uint Size;
            public int Left, Top, Right, Bottom, WorkLeft, WorkTop, WorkRight, WorkBottom;
            public uint Flags;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct NativeRect
        {
            public int Left, Top, Right, Bottom;
            public bool Contains(Point p) { return p.X >= Left && p.X < Right && p.Y >= Top && p.Y < Bottom; }
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct MouseInput { public int X, Y; public uint Data, Flags, Time; public UIntPtr Extra; }
        [StructLayout(LayoutKind.Sequential)]
        private struct Input { public uint Type; public MouseInput Mouse; }

        [DllImport("user32")] private static extern bool SetProcessDpiAwarenessContext(IntPtr value);
        [DllImport("shcore")] private static extern int SetProcessDpiAwareness(int value);
        [DllImport("user32")] private static extern bool SetProcessDPIAware();
        [DllImport("user32")] private static extern int GetSystemMetrics(int index);
        [DllImport("kernel32")] private static extern uint WTSGetActiveConsoleSessionId();
        [DllImport("wtsapi32")] private static extern bool WTSQuerySessionInformationW(
            IntPtr server, int sessionId, int kind, out IntPtr info, out uint size);
        [DllImport("wtsapi32")] private static extern void WTSFreeMemory(IntPtr data);
        [DllImport("user32")] private static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
        [DllImport("user32")] private static extern bool CloseDesktop(IntPtr desktop);
        [DllImport("user32", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern bool GetUserObjectInformationW(IntPtr handle, int index, StringBuilder value,
            uint size, out uint needed);
        [DllImport("user32")] private static extern int GetDisplayConfigBufferSizes(uint flags, out uint paths, out uint modes);
        [DllImport("user32")] private static extern int QueryDisplayConfig(uint flags, ref uint paths,
            [Out] DisplayPath[] pathData, ref uint modes, [Out] DisplayMode[] modeData, IntPtr topology);
        [DllImport("user32")] private static extern int DisplayConfigGetDeviceInfo(ref TargetName name);
        [DllImport("user32")] private static extern IntPtr MonitorFromPoint(Point point, uint flags);
        [DllImport("user32")] private static extern bool GetMonitorInfoW(IntPtr monitor, ref MonitorInfo info);
        [DllImport("user32")] private static extern bool GetClipCursor(out NativeRect rect);
        [DllImport("user32", SetLastError = true)] private static extern bool SetPhysicalCursorPos(int x, int y);
        [DllImport("user32", SetLastError = true)] private static extern bool GetPhysicalCursorPos(out Point point);
        [DllImport("user32")] private static extern short GetAsyncKeyState(int key);
        [DllImport("user32")] private static extern uint SendInput(uint count, ref Input data, int size);
    }
}
