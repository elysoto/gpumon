# Taskbar identity for the GPU monitor, dot-sourced by gpumon.ps1 and make_shortcut.ps1.
#
# Why: Edge gives its --app window its own taskbar group (AppUserModelID "MSEdge.<host>_/")
# but no icon for it, so the taskbar keeps the icon the window had when it appeared: Edge's,
# because the page's favicon loads only afterwards. Giving the window our own ID with a
# relaunch icon (and the shortcut the same ID) makes the taskbar show gpumon.ico, and lets a
# pinned shortcut and the open window share one button.
$GpuMonAppId = 'elysoto.gpumon'

Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Text; using System.Collections.Generic;

namespace GpuMon {
  [StructLayout(LayoutKind.Sequential, Pack = 4)] public struct PROPERTYKEY { public Guid fmtid; public uint pid; }
  [StructLayout(LayoutKind.Explicit)] public struct PROPVARIANT { [FieldOffset(0)] public ushort vt; [FieldOffset(8)] public IntPtr p; [FieldOffset(16)] public IntPtr p2; }
  [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  public interface IPropertyStore {
    int GetCount(out uint c); int GetAt(uint i, out PROPERTYKEY k);
    int GetValue(ref PROPERTYKEY k, out PROPVARIANT v); int SetValue(ref PROPERTYKEY k, ref PROPVARIANT v); int Commit();
  }
  [ComImport, Guid("0000010b-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  public interface IPersistFile {
    int GetClassID(out Guid c); [PreserveSig] int IsDirty();
    int Load([MarshalAs(UnmanagedType.LPWStr)] string f, uint mode);
    int Save([MarshalAs(UnmanagedType.LPWStr)] string f, bool remember);
    int SaveCompleted([MarshalAs(UnmanagedType.LPWStr)] string f); int GetCurFile(out IntPtr f);
  }

  public static class Taskbar {
    static readonly Guid AppUserModel = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3");
    const uint ID = 5, RELAUNCH_COMMAND = 2, RELAUNCH_ICON = 3, RELAUNCH_NAME = 4;

    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("shell32.dll")] static extern int SHGetPropertyStoreForWindow(IntPtr h, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out IPropertyStore ps);

    public static List<IntPtr> Windows(string title) {
      var r = new List<IntPtr>();
      EnumWindows((h, l) => {
        if (IsWindowVisible(h)) { var sb = new StringBuilder(256); GetWindowText(h, sb, 256); if (sb.ToString() == title) r.Add(h); }
        return true;
      }, IntPtr.Zero);
      return r;
    }

    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int hgt, uint flags);
    // Without changing z-order or focus (0x14); without a position, only the size changes (0x2).
    public static void Place(IntPtr h, bool move, int x, int y, int w, int hgt) {
      SetWindowPos(h, IntPtr.Zero, x, y, w, hgt, move ? 0x14u : 0x16u);
    }

    static void Set(IPropertyStore ps, uint pid, string value) {
      var k = new PROPERTYKEY { fmtid = AppUserModel, pid = pid };
      var v = new PROPVARIANT { vt = 31 /* VT_LPWSTR */, p = Marshal.StringToCoTaskMemUni(value) };
      try { Marshal.ThrowExceptionForHR(ps.SetValue(ref k, ref v)); } finally { Marshal.FreeCoTaskMem(v.p); }
    }

    // The relaunch values go in before the ID: the taskbar reads them when the ID changes.
    public static void SetWindow(IntPtr h, string appId, string icon, string name, string command) {
      var iid = typeof(IPropertyStore).GUID; IPropertyStore ps;
      Marshal.ThrowExceptionForHR(SHGetPropertyStoreForWindow(h, ref iid, out ps));
      try {
        Set(ps, RELAUNCH_COMMAND, command); Set(ps, RELAUNCH_NAME, name); Set(ps, RELAUNCH_ICON, icon);
        Set(ps, ID, appId);
      } finally { Marshal.ReleaseComObject(ps); }
    }

    public static void SetShortcut(string lnk, string appId) {
      var link = Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("00021401-0000-0000-C000-000000000046")));
      try {
        var file = (IPersistFile)link;
        Marshal.ThrowExceptionForHR(file.Load(lnk, 2 /* STGM_READWRITE */));
        var ps = (IPropertyStore)link;
        Set(ps, ID, appId);
        Marshal.ThrowExceptionForHR(ps.Commit());
        Marshal.ThrowExceptionForHR(file.Save(lnk, true));
      } finally { Marshal.ReleaseComObject(link); }
    }
  }
}
'@
