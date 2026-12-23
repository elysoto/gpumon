# Windows side of the GPU monitor: started by gpumon.py (WSL) through interop, prints one
# JSON line every 2 s with the Windows processes using each GPU, then exits by itself once
# the monitor's server stops answering (so it never outlives the window).
#
# Why these sources (do not swap for nvidia-smi.exe): on WDDM nvidia-smi.exe lists apps but
# reports "N/A" memory for every one. The "GPU Process Memory" and "GPU Engine" performance
# counters (what Task Manager uses) give VRAM and engine use per process, but name each card
# by its adapter LUID. D3DKMT maps each LUID to its PCI address, which gpumon.py matches to
# nvidia-smi's pci.bus_id. The engine numbers keep Windows' blind spot for compute work
# (WSL shows as "3D" on vmwp, the WSL virtual machine), so card totals still come from nvidia-smi.
param([int]$Port = 28950, [int]$IntervalMs = 2000)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public static class GpuWin {
    [StructLayout(LayoutKind.Sequential)] struct LUID { public uint Low; public int High; }
    [StructLayout(LayoutKind.Sequential)] struct ADAPTERINFO { public uint hAdapter; public LUID Luid; public uint NumOfSources; public int bPrecise; }
    [StructLayout(LayoutKind.Sequential)] struct ENUMADAPTERS2 { public uint NumAdapters; public IntPtr pAdapters; }
    [StructLayout(LayoutKind.Sequential)] struct QUERYADAPTERINFO { public uint hAdapter; public int Type; public IntPtr pData; public uint DataSize; }
    [StructLayout(LayoutKind.Sequential)] struct ADAPTERADDRESS { public uint Bus, Device, Function; }
    [StructLayout(LayoutKind.Sequential)] struct CLOSEADAPTER { public uint hAdapter; }
    [DllImport("gdi32.dll")] static extern int D3DKMTEnumAdapters2(ref ENUMADAPTERS2 p);
    [DllImport("gdi32.dll")] static extern int D3DKMTQueryAdapterInfo(ref QUERYADAPTERINFO p);
    [DllImport("gdi32.dll")] static extern int D3DKMTCloseAdapter(ref CLOSEADAPTER p);
    [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool QueryFullProcessImageNameW(IntPtr h, int flags, StringBuilder name, ref int size);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    const int KMTQAITYPE_ADAPTERADDRESS = 6;

    // "luid_0x00000000_0x00015227" -> "bus:device.function" in hex, e.g. "01:00.0"
    public static Dictionary<string, string> AdapterAddresses() {
        var map = new Dictionary<string, string>();
        var e = new ENUMADAPTERS2();
        if (D3DKMTEnumAdapters2(ref e) != 0 || e.NumAdapters == 0) return map;
        int size = Marshal.SizeOf(typeof(ADAPTERINFO));
        e.pAdapters = Marshal.AllocHGlobal(size * (int)e.NumAdapters);
        try {
            if (D3DKMTEnumAdapters2(ref e) != 0) return map;
            for (int i = 0; i < e.NumAdapters; i++) {
                var a = (ADAPTERINFO)Marshal.PtrToStructure(e.pAdapters + i * size, typeof(ADAPTERINFO));
                var addr = new ADAPTERADDRESS();
                IntPtr buf = Marshal.AllocHGlobal(Marshal.SizeOf(addr));
                try {
                    var q = new QUERYADAPTERINFO { hAdapter = a.hAdapter, Type = KMTQAITYPE_ADAPTERADDRESS, pData = buf, DataSize = (uint)Marshal.SizeOf(addr) };
                    if (D3DKMTQueryAdapterInfo(ref q) == 0) {
                        addr = (ADAPTERADDRESS)Marshal.PtrToStructure(buf, typeof(ADAPTERADDRESS));
                        string key = string.Format("luid_0x{0:x8}_0x{1:x8}", a.Luid.High, a.Luid.Low);
                        map[key] = string.Format("{0:x2}:{1:x2}.{2:x}", addr.Bus, addr.Device, addr.Function);
                    }
                } finally { Marshal.FreeHGlobal(buf); }
                var c = new CLOSEADAPTER { hAdapter = a.hAdapter };
                D3DKMTCloseAdapter(ref c);
            }
        } finally { Marshal.FreeHGlobal(e.pAdapters); }
        return map;
    }

    // Instance names look like "pid_1234_luid_0x00000000_0x00015227_phys_0[_eng_0_engtype_3D]".
    static bool Parse(string inst, out int pid, out string luid, out string engtype) {
        pid = 0; luid = null; engtype = null;
        int hash = inst.IndexOf('#');  // Windows numbers duplicate instance names "name#2"
        if (hash >= 0) inst = inst.Substring(0, hash);
        string[] p = inst.Split('_');
        if (p.Length < 5 || p[0] != "pid" || p[2] != "luid" || !int.TryParse(p[1], out pid)) return false;
        luid = "luid_" + p[3] + "_" + p[4];
        int t = Array.IndexOf(p, "engtype");
        if (t >= 0 && t + 1 < p.Length) engtype = string.Join(" ", p, t + 1, p.Length - t - 1);
        return true;
    }

    static Dictionary<string, CounterSample> prevEngine = new Dictionary<string, CounterSample>();
    static Dictionary<int, string[]> names = new Dictionary<int, string[]>();

    static string[] Describe(int pid) {
        string[] n;
        if (names.TryGetValue(pid, out n)) return n;
        n = new[] { "pid " + pid, "" };
        try { n[0] = Process.GetProcessById(pid).ProcessName; } catch { }
        // Process.MainModule needs read access that system processes (dwm, csrss) refuse;
        // the image path only needs PROCESS_QUERY_LIMITED_INFORMATION, which they allow.
        IntPtr h = OpenProcess(0x1000, false, pid);
        if (h != IntPtr.Zero) {
            try {
                var path = new StringBuilder(1024); int len = path.Capacity;
                if (QueryFullProcessImageNameW(h, 0, path, ref len))
                    n[1] = FileVersionInfo.GetVersionInfo(path.ToString()).FileDescription ?? "";
            } catch { } finally { CloseHandle(h); }
        }
        // Without admin rights even that is refused for processes of other users (dwm runs
        // as DWM-n, vmwp as the VM's account, explorer in another session); those live in
        // System32 or the Windows folder.
        foreach (string dir in new[] { Environment.SystemDirectory, Environment.GetEnvironmentVariable("WINDIR") }) {
            if (n[1] != "" || dir == null) break;
            try {
                string exe = System.IO.Path.Combine(dir, n[0] + ".exe");
                if (System.IO.File.Exists(exe)) n[1] = FileVersionInfo.GetVersionInfo(exe).FileDescription ?? "";
            } catch { }
        }
        names[pid] = n;
        return n;
    }

    class Row { public int Pid; public string Luid; public double MemMb; public Dictionary<string, double> Eng = new Dictionary<string, double>(); }

    public static string Sample(Dictionary<string, string> luids) {
        var rows = new Dictionary<string, Row>();
        Func<int, string, Row> get = (pid, luid) => {
            string k = pid + "|" + luid; Row r;
            if (!rows.TryGetValue(k, out r)) { r = new Row { Pid = pid, Luid = luid }; rows[k] = r; }
            return r;
        };
        var mem = new PerformanceCounterCategory("GPU Process Memory").ReadCategory()["Dedicated Usage"];
        foreach (InstanceData d in mem.Values) {
            int pid; string luid, et;
            if (Parse(d.InstanceName, out pid, out luid, out et) && luids.ContainsKey(luid) && d.RawValue > 0)
                get(pid, luid).MemMb += d.RawValue / 1048576.0;
        }
        // Engine use is a rate: it needs the previous raw sample of the same instance.
        var eng = new PerformanceCounterCategory("GPU Engine").ReadCategory()["Utilization Percentage"];
        var next = new Dictionary<string, CounterSample>();
        foreach (InstanceData d in eng.Values) {
            next[d.InstanceName] = d.Sample;
            CounterSample prev;
            int pid; string luid, et;
            if (!prevEngine.TryGetValue(d.InstanceName, out prev)) continue;
            if (!Parse(d.InstanceName, out pid, out luid, out et) || !luids.ContainsKey(luid)) continue;
            double v = CounterSample.Calculate(prev, d.Sample);
            if (v <= 0) continue;
            var r = get(pid, luid);
            double cur; r.Eng.TryGetValue(et, out cur); r.Eng[et] = cur + v;
        }
        prevEngine = next;

        var live = new HashSet<int>();
        var sb = new StringBuilder("{\"adapters\":{");
        bool first = true;
        foreach (var kv in luids) { if (!first) sb.Append(','); first = false; sb.AppendFormat("\"{0}\":\"{1}\"", kv.Key, kv.Value); }
        sb.Append("},\"procs\":[");
        first = true;
        foreach (var r in rows.Values) {
            // Like Task Manager: a process's use on a card is its busiest engine type there.
            string top = ""; double util = 0;
            foreach (var kv in r.Eng) if (kv.Value > util) { util = kv.Value; top = kv.Key; }
            var n = Describe(r.Pid); live.Add(r.Pid);
            if (!first) sb.Append(','); first = false;
            sb.AppendFormat(System.Globalization.CultureInfo.InvariantCulture,
                "{{\"pid\":{0},\"luid\":\"{1}\",\"mem_mb\":{2:0.0},\"util\":{3:0.0},\"engine\":\"{4}\",\"name\":\"{5}\",\"desc\":\"{6}\"}}",
                r.Pid, r.Luid, r.MemMb, Math.Min(100, util), Esc(top), Esc(n[0]), Esc(n[1]));
        }
        sb.Append("]}");
        foreach (var pid in new List<int>(names.Keys)) if (!live.Contains(pid)) names.Remove(pid);  // pids get reused
        return sb.ToString();
    }

    static string Esc(string s) {
        var sb = new StringBuilder();
        foreach (char c in s) {
            if (c == '"' || c == '\\') sb.Append('\\').Append(c);
            else if (c < ' ') sb.AppendFormat("\\u{0:x4}", (int)c);
            else sb.Append(c);
        }
        return sb.ToString();
    }

    public static bool ServerAlive(int port) {
        try {
            var req = (System.Net.HttpWebRequest)System.Net.WebRequest.Create("http://127.0.0.1:" + port + "/api/ping");
            req.Timeout = 1500; req.Proxy = null;
            using (var resp = req.GetResponse()) return true;
        } catch { return false; }
    }
}
'@

$luids = [GpuWin]::AdapterAddresses()
$misses = 0
while ($true) {
    try {
        [Console]::Out.WriteLine([GpuWin]::Sample($luids))
        [Console]::Out.Flush()
    } catch [System.IO.IOException] {
        exit 0  # the reader (gpumon.py) is gone
    }
    Start-Sleep -Milliseconds $IntervalMs
    if ([GpuWin]::ServerAlive($Port)) { $misses = 0 } elseif (++$misses -ge 3) { exit 0 }
}
