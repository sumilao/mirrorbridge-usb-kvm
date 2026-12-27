// Only compiled by test-helper.sh on macOS. The .NET runtime there lacks
// Microsoft.Win32.SystemEvents. Instantiating a real desktop target is an error.
namespace Microsoft.Win32
{
    internal static class SystemEvents
    {
        public static event System.EventHandler DisplaySettingsChanged
        {
            add { throw new System.PlatformNotSupportedException(); }
            remove { throw new System.PlatformNotSupportedException(); }
        }
        public static event System.EventHandler SessionSwitch
        {
            add { throw new System.PlatformNotSupportedException(); }
            remove { throw new System.PlatformNotSupportedException(); }
        }
    }
}
