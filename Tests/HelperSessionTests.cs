using System;

namespace JingQiao
{
    // Compile with Windows/Session.cs only. No desktop, USB access or real timers.
    internal static class HelperSessionTests
    {
        const byte Probe = 1, Begin = 2, Motion = 3, Action = 4, Pulse = 5, End = 6;
        const byte Ok = 0, NoScreen = 1, Paused = 2, Expired = 3, Rejected = 4;
        const uint Id = 0xfedc1234;

        sealed class Target : ITarget, ITargetFailure
        {
            public byte Failure { get; set; }
            public int Width { get { return 1920; } }
            public int Height { get { return 1080; } }
            public bool Available = true, Accept = true;
            public int Calls, X, Y, Buttons, Wheel, Releases;
            public bool Refresh() { return Available; }
            public bool Apply(int x, int y, byte buttons, int wheel)
            {
                ++Calls;
                if (!Accept) return false;
                X = x; Y = y; Buttons = buttons; Wheel = wheel;
                return true;
            }
            public void Release()
            {
                if (Buttons != 0) ++Releases;
                Buttons = 0;
            }
        }

        static void Check(bool condition, string message)
        {
            if (!condition) throw new Exception(message);
        }

        static byte[] Frame(byte op, int seq = 0, byte buttons = 0, int wheel = 0,
                            int x = 0, int y = 4095, uint id = Id)
        {
            unchecked
            {
                return new byte[] { 0x4a, 0x51, 1, op, (byte)id, (byte)(id >> 8),
                    (byte)(id >> 16), (byte)(id >> 24), (byte)seq, (byte)(seq >> 8),
                    (byte)x, (byte)(x >> 8), (byte)y, (byte)(y >> 8), buttons, (byte)wheel };
            }
        }

        static byte[] Expect(Session session, byte[] request, byte status = Ok, long now = 0)
        {
            var reply = session.Receive(request, now);
            string label = "opcode " + request[3] + ", sequence " + BitConverter.ToUInt16(request, 8);
            Check(reply != null && reply.Length == 16 && reply[3] == (request[3] | 128) &&
                  reply[14] == status && reply[15] == 0, "Unexpected reply for " + label);
            for (int i = 0; i < 10; ++i)
                if (i != 3) Check(reply[i] == request[i], "Reply changed header for " + label);
            return reply;
        }

        static void Handshake()
        {
            var t = new Target { Available = false };
            var s = new Session(t);
            Expect(s, Frame(Probe), NoScreen);
            Expect(s, Frame(Begin), NoScreen);
            Check(!s.Ready && !s.Active && t.Calls == 0, "Entered without a screen");
            t.Available = true;
            var probe = Frame(Probe, 0x9876);
            Array.Resize(ref probe, 64); // HID padding
            var reply = Expect(s, probe);
            Check(BitConverter.ToUInt16(reply, 10) == t.Width && BitConverter.ToUInt16(reply, 12) == t.Height &&
                  s.Ready && !s.Active && t.Calls == 0, "Probe must only advertise the screen");
            Expect(s, Frame(Motion, 1), Expired);
            Expect(s, Frame(Begin, 1), Rejected);
            Expect(s, Frame(Begin, buttons: 1), Rejected);
            Expect(s, Frame(Begin, wheel: 1), Rejected);
            Expect(s, Frame(Begin));
            Expect(s, Frame(Begin, id: 2), 5);
            Expect(s, Frame(Action, 1, 1, id: 2), Expired);
            Check(s.Receive(Frame(End, id: 2), 0) == null && s.Active && t.Calls == 1 &&
                  t.X == 0 && t.Y == 4095, "Unrelated session disturbed pointer");
        }

        static void Drag()
        {
            var t = new Target();
            var s = new Session(t);
            Expect(s, Frame(Begin));
            Expect(s, Frame(Action, 1, 1));
            s.Refresh();
            Expect(s, Frame(Pulse, 2, 1));
            Check(t.Calls == 2 && t.Buttons == 1, "Heartbeat or refresh changed drag");
            Check(s.Receive(Frame(Motion, 4, 1, x: 4095, y: 0), 0) == null &&
                  t.X == 4095 && t.Y == 0 && t.Buttons == 1, "Dropped motion broke drag");
            Expect(s, Frame(Action, 5, 1, -12));
            Check(t.Wheel == -12 && t.Buttons == 1, "Signed wheel lost during drag");
            Expect(s, Frame(Action, 6, 3));
            Expect(s, Frame(Action, 7, 2));
            Expect(s, Frame(Action, 8, 6));
            Check(t.Buttons == 6, "Button chord lost");
            Check(s.Receive(Frame(End, 9), 0) == null && !s.Active && t.Buttons == 0 &&
                  t.Releases == 1, "End left buttons down");
            Expect(s, Frame(Begin), Rejected);
            Expect(s, Frame(Begin, id: 2));
            s.Receive(Frame(End, 9), 0);
            Check(s.Active, "Stale end cancelled a fresh session");
        }

        static void OrderingAndTimeout()
        {
            var t = new Target();
            var s = new Session(t);
            Expect(s, Frame(Begin));
            Expect(s, Frame(Pulse, 32767));
            Expect(s, Frame(Pulse, 65534));
            Expect(s, Frame(Action, 65535, 1));
            Expect(s, Frame(Pulse, 0, 1), now: 200);
            foreach (int seq in new[] { 0, 65535, 32768 })
                Check(s.Receive(Frame(Action, seq), 650) == null, "Stale action acknowledged");
            s.Tick(699);
            Check(s.Active && t.Buttons == 1 && t.Calls == 2, "Expired early or replayed input");
            s.Tick(700);
            Check(!s.Active && t.Releases == 1, "Stale reports extended the 500 ms timeout");
            Expect(s, Frame(Action, 1), Expired, 701);
            Expect(s, Frame(Begin, id: 2), now: 800);
            Expect(s, Frame(Action, 1, 1, id: 2), Expired, 1300);
            Check(t.Buttons == 0, "Expired action applied without watchdog tick");
        }

        static void InvalidReports()
        {
            var t = new Target();
            var s = new Session(t);
            var badMagic = Frame(Begin); badMagic[0] = 0;
            var badVersion = Frame(Begin); badVersion[2] = 2;
            foreach (var bytes in new[] { null, new byte[15], badMagic, badVersion,
                                          Frame(0), Frame(7), Frame(Begin, id: 0) })
                Check(s.Receive(bytes, 0) == null && !s.Active && t.Calls == 0, "Malformed frame accepted");
            foreach (var bad in new[] {
                Frame(Motion, 2, 1, x: 4096), Frame(Motion, 2, 1, y: 65535),
                Frame(Motion, 2, 0), Frame(Motion, 2, 1, 1), Frame(Action, 2, 9),
                Frame(Action, 2, 1), Frame(Action, 2, 2), Frame(Action, 2, 0, 1),
                Frame(Action, 2, 1, -128), Frame(Action, 2, 1, 13), Frame(Pulse, 2, 0),
                Frame(Pulse, 2, 1, 1) })
            {
                t = new Target();
                s = new Session(t);
                Expect(s, Frame(Begin));
                Expect(s, Frame(Action, 1, 1));
                Expect(s, bad, Rejected);
                Check(!s.Active && t.Calls == 2 && t.Releases == 1, "Invalid input reached target");
            }
        }

        static void Interruptions()
        {
            var t = new Target();
            var s = new Session(t);
            Expect(s, Frame(Begin));
            Expect(s, Frame(Action, 1, 1));
            s.Enabled = false;
            s.Tick(10);
            Expect(s, Frame(Probe), Paused, 11);
            Expect(s, Frame(Begin, id: 2), Paused, 12);
            Check(!s.Active && t.Releases == 1, "Pause left drag active");
            s.Enabled = true;
            Expect(s, Frame(Begin, id: 2), now: 20);
            Expect(s, Frame(Action, 1, 2, id: 2), now: 21);
            t.Available = false;
            s.Refresh();
            Check(!s.Active && !s.Ready && t.Releases == 2, "Lost screen retained control");
            t.Available = true;
            Expect(s, Frame(Begin, id: 3), now: 30);
            Expect(s, Frame(Action, 1, 4, id: 3), now: 31);
            t.Accept = false;
            Expect(s, Frame(Motion, 2, 4, id: 3), Rejected, 32);
            Check(!s.Active && t.Releases == 3, "Failed apply left button down");
        }

        static void PositionErrors()
        {
            var t = new Target { Accept = false };
            var s = new Session(t);
            for (byte error = 6; error <= 11; error++)
            {
                t.Failure = error;
                Expect(s, Frame(Probe));
                Expect(s, Frame(Begin, id: error), error);
                Check(!s.Active, "Rejected session must end");
                Expect(s, Frame(Probe));
            }
            t.Accept = true;
            t.Failure = 0;
            Expect(s, Frame(Begin));
            Expect(s, Frame(Begin, id: 2), 5, 200);
            Expect(s, Frame(Begin, id: 2), Ok, 501);
        }

        static void Main()
        {
            PositionErrors();
            Handshake();
            Drag();
            OrderingAndTimeout();
            InvalidReports();
            Interruptions();
            Console.WriteLine("HelperSessionTests passed");
        }
    }
}
