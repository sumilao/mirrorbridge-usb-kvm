using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace JingQiao
{
    // CH9329 V1.8, mode 0, interface 3. The UART side wraps the data in
    // 0x06 / 0x87 frames. Windows sees a zero report ID, a length byte and up to 63 data bytes.
    internal sealed class HidLink : IDisposable
    {
        const int ReportSize = 65;
        const string Prefix = @"\\?\hid#vid_1a86&pid_e129&mi_03";
        readonly object gate = new object();
        readonly Queue<byte[]> outgoing = new Queue<byte[]>();
        readonly ManualResetEvent stop = new ManualResetEvent(false);
        readonly AutoResetEvent wake = new AutoResetEvent(false);
        bool started, disposed, connected;
        string lastStatus;

        // Events run on the worker. UI consumers must marshal to their form.
        public event Action<byte[]> Received;
        public event Action<string> Status;
        public bool Connected { get { lock (gate) return connected; } }

        public void Start()
        {
            lock (gate)
            {
                if (disposed || started) return;
                started = true;
                new Thread(Run) { IsBackground = true, Name = "CH9329 HID" }.Start();
            }
        }

        // Success means queued for this connection only. Never block a caller
        // on USB or accumulate a long backlog of outdated pointer updates.
        public bool Send(byte[] payload)
        {
            if (payload == null || payload.Length < 1 || payload.Length > ReportSize - 2) return false;
            lock (gate)
            {
                if (!connected || outgoing.Count >= 4) return false;
                byte[] report = new byte[ReportSize];
                report[1] = (byte)payload.Length;
                Buffer.BlockCopy(payload, 0, report, 2, payload.Length);
                outgoing.Enqueue(report);
                wake.Set();
                return true;
            }
        }

        public void Dispose()
        {
            lock (gate)
            {
                if (disposed) return;
                disposed = true;
                connected = false;
                outgoing.Clear();
                if (started) stop.Set();
                else { stop.Dispose(); wake.Dispose(); }
            }
        }

        void Notify(string message)
        {
            if (lastStatus == message || stop.WaitOne(0)) return;
            lastStatus = message;
            Action<string> handler = Status;
            if (handler != null) handler(message);
        }

        void Run()
        {
            try
            {
                do
                {
                    try
                    {
                        using (SafeFileHandle device = Open())
                        {
                            if (device == null) Notify("等待连接 CH9329 自定义 HID");
                            else Exchange(device);
                        }
                    }
                    catch (Exception ex)
                    {
                        Notify("CH9329 正在重连 · " + ex.Message);
                    }
                } while (!stop.WaitOne(1000));
            }
            finally
            {
                lock (gate)
                {
                    disposed = true;
                    connected = false;
                    outgoing.Clear();
                    stop.Dispose();
                    wake.Dispose();
                }
            }
        }

        void Exchange(SafeFileHandle device)
        {
            using (Transfer input = new Transfer(device))
            using (Transfer output = new Transfer(device))
            {
                input.Begin(null);
                lock (gate)
                {
                    if (disposed) return;
                    connected = true;
                }
                try
                {
                    Notify("CH9329 自定义 HID 已连接");
                    WaitHandle[] signals = { stop, output.Done, input.Done, wake };
                    Stopwatch writing = new Stopwatch();
                    while (!stop.WaitOne(0))
                    {
                        byte[] report = null;
                        lock (gate)
                            if (!writing.IsRunning && outgoing.Count > 0) report = outgoing.Dequeue();
                        if (report != null)
                        {
                            output.Begin(report);
                            writing.Restart();
                        }
                        int timeout = writing.IsRunning ? 1500 - (int)writing.ElapsedMilliseconds : Timeout.Infinite;
                        if (writing.IsRunning && timeout <= 0) throw new IOException("HID 写入超时");
                        switch (WaitHandle.WaitAny(signals, timeout))
                        {
                            case 0: return;
                            case 1:
                                if (output.Finish() != ReportSize) throw new IOException("HID 写入不完整");
                                writing.Stop();
                                break;
                            case 2:
                                byte[] payload = input.ReadPayload();
                                input.Begin(null);
                                Action<byte[]> handler = Received;
                                if (handler != null && Connected) handler(payload);
                                break;
                            case WaitHandle.WaitTimeout: throw new IOException("HID 写入超时");
                        }
                    }
                }
                finally
                {
                    lock (gate) { connected = false; outgoing.Clear(); }
                }
            }
        }

        // Two independent OVERLAPPED requests keep a read outstanding during
        // slow writes. Each buffer remains allocated until completion or cancel.
        sealed class Transfer : IDisposable
        {
            public readonly ManualResetEvent Done = new ManualResetEvent(false);
            readonly SafeFileHandle device;
            readonly IntPtr request, buffer;
            bool pending;

            public Transfer(SafeFileHandle device)
            {
                this.device = device;
                int size = Marshal.SizeOf(typeof(NativeOverlapped));
                request = Marshal.AllocHGlobal(size + ReportSize);
                buffer = IntPtr.Add(request, size);
            }

            public void Begin(byte[] report)
            {
                var overlap = new NativeOverlapped { EventHandle = Done.SafeWaitHandle.DangerousGetHandle() };
                Marshal.StructureToPtr(overlap, request, false);
                int count;
                bool ok;
                if (report == null) ok = ReadFile(device, buffer, ReportSize, out count, request);
                else
                {
                    Marshal.Copy(report, 0, buffer, ReportSize);
                    ok = WriteFile(device, buffer, ReportSize, out count, request);
                }
                int error = Marshal.GetLastWin32Error();
                if (!ok && error != 997) throw new Win32Exception(error); // ERROR_IO_PENDING
                pending = true;
                if (ok) Done.Set();
            }

            public int Finish()
            {
                int count;
                if (!GetOverlappedResult(device, request, out count, true)) throw new Win32Exception();
                pending = false;
                Done.Reset();
                return count;
            }

            public byte[] ReadPayload()
            {
                int count = Finish();
                if (count < 2 || count > ReportSize || Marshal.ReadByte(buffer) != 0)
                    throw new IOException("CH9329 报告格式不匹配");
                int length = Marshal.ReadByte(buffer, 1);
                if (length < 1 || length > count - 2) return new byte[0];
                byte[] payload = new byte[length];
                Marshal.Copy(IntPtr.Add(buffer, 2), payload, 0, length);
                return payload;
            }

            public void Dispose()
            {
                if (pending)
                {
                    CancelIoEx(device, request);
                    int ignored;
                    GetOverlappedResult(device, request, out ignored, true);
                }
                Marshal.FreeHGlobal(request);
                Done.Dispose();
            }
        }

        static SafeFileHandle Open()
        {
            Guid hid;
            HidD_GetHidGuid(out hid);
            int length;
            if (CM_Get_Device_Interface_List_SizeW(out length, ref hid, IntPtr.Zero, 0) != 0 || length <= 1)
                return null;
            char[] paths = new char[length];
            if (CM_Get_Device_Interface_ListW(ref hid, IntPtr.Zero, paths, length, 0) != 0) return null;
            string selected = null;
            foreach (string path in new string(paths).Split('\0'))
            {
                // Filter before CreateFile so keyboard/mouse interfaces never open.
                if (!path.StartsWith(Prefix + "#", StringComparison.OrdinalIgnoreCase) &&
                    !path.StartsWith(Prefix + "&col", StringComparison.OrdinalIgnoreCase)) continue;
                if (selected != null) throw new IOException("请仅连接一根 CH9329 键鼠线");
                selected = path;
            }
            if (selected == null) return null;
            // GENERIC_READ | GENERIC_WRITE, shared, OPEN_EXISTING, FILE_FLAG_OVERLAPPED.
            SafeFileHandle device = CreateFileW(selected, 0xc0000000, 3, IntPtr.Zero, 3, 0x40000000, IntPtr.Zero);
            try
            {
                if (device.IsInvalid) throw new Win32Exception();
                var id = new Attributes { Size = Marshal.SizeOf(typeof(Attributes)) };
                if (!HidD_GetAttributes(device, ref id) || id.Vendor != 0x1a86 || id.Product != 0xe129)
                    throw new IOException("CH9329 设备标识不匹配");
                IntPtr data;
                if (!HidD_GetPreparsedData(device, out data)) throw new Win32Exception();
                try
                {
                    Caps caps;
                    if (HidP_GetCaps(data, out caps) != 0x110000 || caps.Page != 0xffa0 || caps.Usage != 1 ||
                        caps.InputLength != ReportSize || caps.OutputLength != ReportSize)
                        throw new IOException("CH9329 自定义 HID 描述符不匹配");
                }
                finally { HidD_FreePreparsedData(data); }
                return device;
            }
            catch { device.Dispose(); throw; }
        }

        [StructLayout(LayoutKind.Sequential)]
        struct Attributes { public int Size; public ushort Vendor, Product, Version; }
        [StructLayout(LayoutKind.Sequential, Size = 64)] // HIDP_CAPS including unused trailing fields
        struct Caps { public ushort Usage, Page, InputLength, OutputLength; }
        [DllImport("hid.dll")] static extern void HidD_GetHidGuid(out Guid guid);
        [DllImport("hid.dll")] [return: MarshalAs(UnmanagedType.U1)]
        static extern bool HidD_GetAttributes(SafeFileHandle file, ref Attributes attributes);
        [DllImport("hid.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.U1)]
        static extern bool HidD_GetPreparsedData(SafeFileHandle file, out IntPtr data);
        [DllImport("hid.dll")] [return: MarshalAs(UnmanagedType.U1)]
        static extern bool HidD_FreePreparsedData(IntPtr data);
        [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr data, out Caps caps);
        [DllImport("cfgmgr32.dll", ExactSpelling = true)]
        static extern int CM_Get_Device_Interface_List_SizeW(out int size, ref Guid guid, IntPtr id, int flags);
        [DllImport("cfgmgr32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
        static extern int CM_Get_Device_Interface_ListW(ref Guid guid, IntPtr id, [Out] char[] paths, int size, int flags);
        [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint mode, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool ReadFile(SafeFileHandle file, IntPtr data, int size, out int read, IntPtr request);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool WriteFile(SafeFileHandle file, IntPtr data, int size, out int written, IntPtr request);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetOverlappedResult(SafeFileHandle file, IntPtr request, out int count, bool wait);
        [DllImport("kernel32.dll")] static extern bool CancelIoEx(SafeFileHandle file, IntPtr request);
    }
}
