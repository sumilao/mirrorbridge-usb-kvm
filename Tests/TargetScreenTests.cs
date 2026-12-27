using System;
using System.Drawing;

namespace JingQiao
{
    // Pure geometry checks. Never construct a desktop target or call Windows APIs.
    internal static class TargetScreenTests
    {
        static void Check(bool condition)
        {
            if (!condition) throw new Exception("Unexpected target screen mapping or eligibility");
        }
        static void TestEligibility()
        {
            // Locate has already verified the hardware ID and excluded clones.
            var origin = new Rectangle(0, 0, 1920, 1080);
            var secondary = new Rectangle(-1920, 350, 1920, 1080);
            Check(TargetScreen.AcceptMonitor(secondary, secondary, primary: false, soleOutput: false));
            Check(!TargetScreen.AcceptMonitor(origin, origin, primary: true, soleOutput: false));
            Check(TargetScreen.AcceptMonitor(origin, origin, primary: true, soleOutput: true));
            Check(TargetScreen.AcceptMonitor(origin, origin, primary: false, soleOutput: true));

            // A single output still requires exact bounds after a layout change.
            foreach (var expected in new[] { origin, secondary })
            {
                bool sole = expected == origin;
                foreach (var actual in new[] {
                    new Rectangle(expected.X + 1, expected.Y, expected.Width, expected.Height),
                    new Rectangle(expected.X, expected.Y - 1, expected.Width, expected.Height),
                    new Rectangle(expected.X, expected.Y, expected.Width - 1, expected.Height),
                    new Rectangle(expected.X, expected.Y, expected.Width, expected.Height + 1) })
                    Check(!TargetScreen.AcceptMonitor(expected, actual, primary: sole, soleOutput: sole));
            }
        }
        static void Test(Rectangle area)
        {
            Check(TargetScreen.Map(area, 0, 0) == area.Location);
            Check(TargetScreen.Map(area, 4095, 4095) == new Point(area.Right - 1, area.Bottom - 1));
            Point previous = area.Location;
            for (int i = 0; i <= 4095; i++)
            {
                Point actual = TargetScreen.Map(area, i, i);
                Check(area.Contains(actual));
                Check(actual.X >= previous.X && actual.Y >= previous.Y);
                Check(actual.X - previous.X <= 1 && actual.Y - previous.Y <= 1);
                previous = actual;
            }
        }
        public static void Main()
        {
            TestEligibility();
            Test(new Rectangle(0, 0, 1920, 1080));
            Test(new Rectangle(2560, 0, 1920, 1080));
            Test(new Rectangle(-1920, 350, 1920, 1080));
            Test(new Rectangle(0, -2160, 3840, 2160));
            Test(new Rectangle(550, 1600, 1080, 1920));
            Test(new Rectangle(1920, 0, 1, 1));
            bool rejected = false;
            try { TargetScreen.Map(new Rectangle(2560, 0, 1920, 1080), -1, 0); }
            catch (ArgumentOutOfRangeException) { rejected = true; }
            Check(rejected);
            Console.WriteLine("TargetScreenTests passed");
        }
    }
}
