using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;

namespace QuickTransfer.Services;

internal static class FileLockResolver
{
    private const int ErrorMoreData = 234;

    public static string[] DescribeLockers(IReadOnlyList<string> paths)
    {
        return FindLockingProcesses(paths)
            .Select(locker => string.IsNullOrWhiteSpace(locker.AppName) ? locker.ProcessName : locker.AppName)
            .Where(name => !string.IsNullOrWhiteSpace(name))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .ToArray();
    }

    private static List<LockingProcess> FindLockingProcesses(IReadOnlyList<string> paths)
    {
        var result = new List<LockingProcess>();
        var files = paths.Where(File.Exists).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        if (files.Length == 0) return result;

        var sessionKey = Guid.NewGuid().ToString("N");
        if (RmStartSession(out var session, 0, sessionKey) != 0) return result;
        try
        {
            if (RmRegisterResources(session, (uint)files.Length, files, 0, IntPtr.Zero, 0, null) != 0)
                return result;

            uint needed = 0;
            uint count = 0;
            uint reasons = 0;
            var status = RmGetList(session, out needed, ref count, null, ref reasons);
            if (status != ErrorMoreData || needed == 0) return result;

            var infos = new RmProcessInfo[needed];
            count = needed;
            if (RmGetList(session, out needed, ref count, infos, ref reasons) != 0) return result;

            var seen = new HashSet<int>();
            for (var index = 0; index < count; index++)
            {
                var pid = infos[index].Process.ProcessId;
                if (!seen.Add(pid)) continue;
                var processName = "";
                try
                {
                    using var process = Process.GetProcessById(pid);
                    processName = process.ProcessName;
                }
                catch { }
                result.Add(new LockingProcess(pid, processName, infos[index].AppName ?? ""));
            }
        }
        catch (Exception error)
        {
            Trace.WriteLine("查询文件占用进程失败：" + error.Message);
        }
        finally
        {
            RmEndSession(session);
        }
        return result;
    }

    private readonly record struct LockingProcess(int Pid, string ProcessName, string AppName);

    [StructLayout(LayoutKind.Sequential)]
    private struct RmUniqueProcess
    {
        public int ProcessId;
        public System.Runtime.InteropServices.ComTypes.FILETIME ProcessStartTime;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct RmProcessInfo
    {
        public RmUniqueProcess Process;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string AppName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
        public string ServiceShortName;
        public int ApplicationType;
        public uint AppStatus;
        public uint SessionId;
        [MarshalAs(UnmanagedType.Bool)]
        public bool Restartable;
    }

    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
    private static extern int RmStartSession(out uint sessionHandle, int sessionFlags, string sessionKey);

    [DllImport("rstrtmgr.dll")]
    private static extern int RmEndSession(uint sessionHandle);

    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
    private static extern int RmRegisterResources(
        uint sessionHandle,
        uint fileCount,
        string[] fileNames,
        uint applicationCount,
        IntPtr applications,
        uint serviceCount,
        string[]? serviceNames);

    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
    private static extern int RmGetList(
        uint sessionHandle,
        out uint processInfoNeeded,
        ref uint processInfoCount,
        [In, Out] RmProcessInfo[]? affectedApps,
        ref uint rebootReasons);
}
