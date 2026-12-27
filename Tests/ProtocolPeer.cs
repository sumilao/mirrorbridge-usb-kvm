using System;
using System.Drawing;

namespace JingQiao
{
    // No HID device or native window is needed. Verify a drag on the camera
    // display through the production parser and the production coordinate map.
    internal sealed class ProtocolPeer : ITarget
    {
        public int Width { get { return 1920; } }
        public int Height { get { return 1080; } }
        public bool Refresh() { return true; }
        int applied;
        public bool Apply(int x, int y, byte buttons, int wheel)
        {
            var area = new Rectangle(2560, 0, Width, Height);
            var point = TargetScreen.Map(area, x, y);
            int axis = applied < 2 ? 0 : applied <= 4097 ? applied - 2 : Math.Max(0, 8193 - applied);
            if (x != axis || y != axis || !area.Contains(point) ||
                (x == 0 && point.X != area.Left) || (x == 4095 && point.X != area.Right - 1))
                throw new Exception("Invalid position at " + applied);
            if (buttons != (applied >= 1 && applied <= 8193 ? 1 : 0) ||
                wheel != (applied == 8195 ? -3 : 0))
                throw new Exception("Invalid button or wheel at " + applied);
            applied++;
            return true;
        }
        public void Release() {}
        static void Main()
        {
            var target = new ProtocolPeer();
            var session = new Session(target);
            string line;
            int now = 0;
            while ((line = Console.ReadLine()) != null)
            {
                var reply = session.Receive(Convert.FromBase64String(line), now++);
                if (reply != null) Console.WriteLine(Convert.ToBase64String(reply));
            }
            if (session.Active || target.applied != 8196) throw new Exception("Incomplete session");
        }
    }
}
