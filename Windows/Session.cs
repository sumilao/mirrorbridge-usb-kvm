// Session logic is independent of the desktop and HID APIs so it can be tested offline.
using System;

namespace JingQiao
{
    internal interface ITarget
    {
        int Width { get; }
        int Height { get; }
        bool Refresh();
        bool Apply(int x, int y, byte buttons, int wheel);
        void Release();
    }

    internal interface ITargetFailure
    {
        byte Failure { get; }
    }

    // 16 bytes, little endian: JQ, version, opcode, session, sequence, x, y, buttons, wheel.
    // Replies set bit 7 of the opcode and replace buttons with the result code.
    internal sealed class Session
    {
        const byte Probe = 1, Begin = 2, Motion = 3, Action = 4, Pulse = 5, End = 6;
        const byte NoScreen = 1, Paused = 2, Expired = 3, Rejected = 4, Busy = 5;
        byte FailureOr(byte fallback)
        {
            var diagnostic = target as ITargetFailure;
            if (diagnostic == null) return fallback;
            byte code = diagnostic.Failure;
            return code >= 6 && code <= 11 ? code : fallback;
        }
        readonly ITarget target;
        uint session;
        ushort sequence;
        byte held;
        long last;
        public bool Enabled = true;
        public bool Ready { get; private set; }
        public bool Active { get { return session != 0; } }
        // An ended session cannot be reopened by a delayed copy of its Begin.
        readonly uint[] closed = new uint[32];
        int nextClosed;

        public Session(ITarget target) { this.target = target; }
        public void Stop()
        {
            if (Active) closed[nextClosed++ % closed.Length] = session;
            session = 0;
            held = 0;
            target.Release();
        }
        public void Tick(long now)
        {
            if (!Enabled || (Active && now - last >= 500)) Stop();
        }
        public void Refresh()
        {
            Ready = target.Refresh();
            if (!Ready) Stop();
        }

        public byte[] Receive(byte[] data, long now)
        {
            if (data == null || data.Length < 16 || data[0] != 0x4a || data[1] != 0x51 || data[2] != 1) return null;
            byte op = data[3];
            if (op < Probe || op > End) return null;
            uint id = BitConverter.ToUInt32(data, 4);
            if (id == 0) return null;
            ushort seq = BitConverter.ToUInt16(data, 8);
            int x = BitConverter.ToUInt16(data, 10), y = BitConverter.ToUInt16(data, 12);
            byte buttons = data[14];
            int wheel = unchecked((sbyte)data[15]);
            Tick(now);
            if (op == Probe)
            {
                if (!Active) Refresh();
                var reply = Reply(data, !Enabled ? Paused : (!Ready ? FailureOr(NoScreen) : (byte)0));
                if (Ready)
                {
                    Put(reply, 10, target.Width);
                    Put(reply, 12, target.Height);
                }
                return reply;
            }
            if (op == End)
            {
                if (session == id) Stop();
                return null;
            }
            if (!Enabled) return Reply(data, Paused);
            if (op == Begin)
            {
                if (seq != 0 || buttons != 0 || wheel != 0 || Array.IndexOf(closed, id) >= 0)
                    return Reply(data, Rejected);
                if (Active) return Reply(data, Busy);
                Refresh();
                if (!Ready) return Reply(data, FailureOr(NoScreen));
                session = id;
            }
            else
            {
                if (session != id) return Reply(data, Expired);
                ushort step = unchecked((ushort)(seq - sequence));
                if (step == 0 || step >= 0x8000) return null;
            }
            sequence = seq;
            last = now;
            if (op == Pulse)
            {
                if (buttons == held && wheel == 0) return Reply(data, 0);
                Stop();
                return Reply(data, Rejected);
            }
            if (x > 4095 || y > 4095 || buttons > 7 || Math.Abs(wheel) > 12 ||
                (op == Motion && (buttons != held || wheel != 0)) ||
                (op == Action && (wheel == 0 ? !SingleBit(buttons ^ held) : buttons != held)))
            {
                Stop();
                return Reply(data, Rejected);
            }
            if (!target.Apply(x, y, buttons, wheel))
            {
                byte reason = FailureOr(Rejected);
                Stop();
                return Reply(data, reason);
            }
            held = buttons;
            return op == Motion ? null : Reply(data, 0);
        }
        static bool SingleBit(int n) { return n == 1 || n == 2 || n == 4; }
        static void Put(byte[] b, int at, int value)
        {
            b[at] = (byte)value;
            b[at + 1] = (byte)(value >> 8);
        }
        static byte[] Reply(byte[] data, byte status)
        {
            var result = new byte[16];
            Array.Copy(data, result, 14);
            result[3] |= 0x80;
            result[14] = status;
            return result;
        }
    }
}
