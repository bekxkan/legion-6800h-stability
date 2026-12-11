using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.ServiceProcess;
using System.Threading;
using Microsoft.Win32;

namespace LegionStability
{
    public sealed class LegionPowerGuardService : ServiceBase
    {
        private const string ServiceNameConst = "LegionPowerGuard";
        private const string ConfigRegSubKey = @"SOFTWARE\LegionStability";
        private const string PowerSchemesRegSubKey = @"SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes";
        private const string LogDir = @"C:\LegionStability";
        private const string LogFile = @"C:\LegionStability\guard.log";
        private const long MaxLogBytes = 262144;

        private const int DefaultMinPercent = 80;
        private const int MinAllowedPercent = 50;
        private const int MaxAllowedPercent = 100;

        private const uint DEVICE_NOTIFY_CALLBACK = 2;
        private const uint ACCESS_SCHEME = 16;
        private const uint ERROR_SUCCESS = 0;
        private const uint ERROR_NO_MORE_ITEMS = 259;

        private const int HKEY_LOCAL_MACHINE_VAL = unchecked((int)0x80000002);
        private const int KEY_NOTIFY = 0x0010;
        private const uint REG_NOTIFY_CHANGE_NAME = 0x00000001;
        private const uint REG_NOTIFY_CHANGE_LAST_SET = 0x00000004;

        private static readonly Guid GUID_SUB_PROCESSOR = new Guid("54533251-82be-4824-96c1-47b60b740d00");
        private static readonly Guid GUID_PROCTHROTTLEMIN = new Guid("893dee8e-2bef-41e0-89c6-b55d0929964c");
        private static readonly Guid GUID_POWERSCHEME_PERSONALITY = new Guid("245d8541-3943-4422-b025-13a784f679b7");
        private static readonly Guid GUID_ACDC_POWER_SOURCE = new Guid("5d3e9a59-e9d5-4b00-a6bd-ff34ff516548");

        [StructLayout(LayoutKind.Sequential)]
        private struct DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS
        {
            public DeviceNotifyCallbackRoutine Callback;
            public IntPtr Context;
        }

        private delegate uint DeviceNotifyCallbackRoutine(IntPtr context, uint type, IntPtr setting);

        [DllImport("powrprof.dll", SetLastError = true)]
        private static extern uint PowerEnumerate(
            IntPtr rootPowerKey,
            IntPtr schemeGuid,
            IntPtr subGroupOfPowerSettingsGuid,
            uint accessFlags,
            uint index,
            IntPtr buffer,
            ref uint bufferSize);

        [DllImport("powrprof.dll", SetLastError = true)]
        private static extern uint PowerGetActiveScheme(
            IntPtr userRootPowerKey,
            out IntPtr activePolicyGuid);

        [DllImport("powrprof.dll", SetLastError = true)]
        private static extern uint PowerSetActiveScheme(
            IntPtr userRootPowerKey,
            ref Guid schemeGuid);

        [DllImport("powrprof.dll", SetLastError = true)]
        private static extern uint PowerReadACValueIndex(
            IntPtr rootPowerKey,
            ref Guid schemeGuid,
            ref Guid subGroupOfPowerSettingsGuid,
            ref Guid powerSettingGuid,
            out uint acValueIndex);

        [DllImport("powrprof.dll", SetLastError = true)]
        private static extern uint PowerReadDCValueIndex(
            IntPtr rootPowerKey,
            ref Guid schemeGuid,
            ref Guid subGroupOfPowerSettingsGuid,
            ref Guid powerSettingGuid,
            out uint dcValueIndex);

        [DllImport("powrprof.dll", SetLastError = true)]
        private static extern uint PowerWriteACValueIndex(
            IntPtr rootPowerKey,
            ref Guid schemeGuid,
            ref Guid subGroupOfPowerSettingsGuid,
            ref Guid powerSettingGuid,
            uint acValueIndex);

        [DllImport("powrprof.dll", SetLastError = true)]
        private static extern uint PowerWriteDCValueIndex(
            IntPtr rootPowerKey,
            ref Guid schemeGuid,
            ref Guid subGroupOfPowerSettingsGuid,
            ref Guid powerSettingGuid,
            uint dcValueIndex);

        [DllImport("powrprof.dll", SetLastError = true)]
        private static extern uint PowerSettingRegisterNotification(
            ref Guid settingGuid,
            uint flags,
            ref DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS recipient,
            out IntPtr registrationHandle);

        [DllImport("powrprof.dll", SetLastError = true)]
        private static extern uint PowerSettingUnregisterNotification(
            IntPtr registrationHandle);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr LocalFree(IntPtr hMem);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        private static extern int RegOpenKeyEx(
            IntPtr hKey,
            string lpSubKey,
            int ulOptions,
            int samDesired,
            out IntPtr phkResult);

        [DllImport("advapi32.dll")]
        private static extern int RegCloseKey(IntPtr hKey);

        [DllImport("advapi32.dll")]
        private static extern int RegNotifyChangeKeyValue(
            IntPtr hKey,
            [MarshalAs(UnmanagedType.Bool)] bool bWatchSubtree,
            uint dwNotifyFilter,
            IntPtr hEvent,
            [MarshalAs(UnmanagedType.Bool)] bool fAsynchronous);

        private readonly object _enforceLock = new object();
        private readonly ManualResetEvent _stopEvent = new ManualResetEvent(false);

        private DeviceNotifyCallbackRoutine _pinnedCallback;
        private IntPtr _personalityRegHandle = IntPtr.Zero;
        private IntPtr _acdcRegHandle = IntPtr.Zero;
        private Thread _regWatchThread;

        public LegionPowerGuardService()
        {
            ServiceName = ServiceNameConst;
            CanHandlePowerEvent = true;
            CanShutdown = true;
        }

        public static int Main(string[] args)
        {
            if (args != null && args.Length > 0)
            {
                string cmd = args[0].Trim().ToLowerInvariant();
                uint target = ReadConfiguredMinPercent();
                if (args.Length > 1)
                {
                    uint parsed;
                    if (uint.TryParse(args[1], out parsed))
                    {
                        target = ClampPercent(parsed);
                    }
                }

                if (cmd == "--apply-once")
                {
                    int changed = EnforceAllSchemes(target, true, "cli-apply-once");
                    Console.WriteLine("Applied MinPercent=" + target + "% (schemes updated: " + changed + ")");
                    return 0;
                }

                if (cmd == "--check")
                {
                    return PrintAndVerifyStatus(target);
                }
            }

            ServiceBase.Run(new LegionPowerGuardService());
            return 0;
        }

        protected override void OnStart(string[] args)
        {
            uint minPct = ReadConfiguredMinPercent();
            WriteLog("Service starting (MinPercent=" + minPct + "%)");

            SafeEnforce("startup");

            _pinnedCallback = new DeviceNotifyCallbackRoutine(OnPowerSettingNotification);
            RegisterNotification(GUID_POWERSCHEME_PERSONALITY, ref _personalityRegHandle, "POWERSCHEME_PERSONALITY");
            RegisterNotification(GUID_ACDC_POWER_SOURCE, ref _acdcRegHandle, "ACDC_POWER_SOURCE");

            _stopEvent.Reset();
            _regWatchThread = new Thread(RegistryWatcherLoop);
            _regWatchThread.IsBackground = true;
            _regWatchThread.Name = "PowerSchemesRegWatcher";
            _regWatchThread.Start();
        }

        protected override void OnStop()
        {
            WriteLog("Service stopping");
            _stopEvent.Set();

            UnregisterNotification(ref _personalityRegHandle);
            UnregisterNotification(ref _acdcRegHandle);

            if (_regWatchThread != null && _regWatchThread.IsAlive)
            {
                _regWatchThread.Join(2000);
            }
        }

        protected override void OnShutdown()
        {
            OnStop();
            base.OnShutdown();
        }

        protected override bool OnPowerEvent(PowerBroadcastStatus powerStatus)
        {
            if (powerStatus == PowerBroadcastStatus.ResumeSuspend ||
                powerStatus == PowerBroadcastStatus.ResumeAutomatic ||
                powerStatus == PowerBroadcastStatus.PowerStatusChange)
            {
                SafeEnforce("power-event:" + powerStatus);
            }
            return base.OnPowerEvent(powerStatus);
        }

        private void RegisterNotification(Guid settingGuid, ref IntPtr handle, string label)
        {
            DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS param = new DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS
            {
                Callback = _pinnedCallback,
                Context = IntPtr.Zero
            };
            uint err = PowerSettingRegisterNotification(ref settingGuid, DEVICE_NOTIFY_CALLBACK, ref param, out handle);
            if (err != ERROR_SUCCESS)
            {
                WriteLog("WARN: PowerSettingRegisterNotification(" + label + ") failed rc=" + err);
            }
        }

        private static void UnregisterNotification(ref IntPtr handle)
        {
            if (handle != IntPtr.Zero)
            {
                PowerSettingUnregisterNotification(handle);
                handle = IntPtr.Zero;
            }
        }

        private uint OnPowerSettingNotification(IntPtr context, uint type, IntPtr setting)
        {
            SafeEnforce("power-notify");
            return 0;
        }

        private void RegistryWatcherLoop()
        {
            IntPtr hKey = IntPtr.Zero;
            AutoResetEvent regEvent = new AutoResetEvent(false);
            WaitHandle[] waitHandles = new WaitHandle[] { _stopEvent, regEvent };

            try
            {
                int rc = RegOpenKeyEx(
                    new IntPtr(HKEY_LOCAL_MACHINE_VAL),
                    PowerSchemesRegSubKey,
                    0,
                    KEY_NOTIFY,
                    out hKey);

                if (rc != 0 || hKey == IntPtr.Zero)
                {
                    WriteLog("WARN: RegOpenKeyEx(PowerSchemes) failed rc=" + rc);
                    return;
                }

                while (!_stopEvent.WaitOne(0))
                {
                    int notifyRc = RegNotifyChangeKeyValue(
                        hKey,
                        true,
                        REG_NOTIFY_CHANGE_NAME | REG_NOTIFY_CHANGE_LAST_SET,
                        regEvent.SafeWaitHandle.DangerousGetHandle(),
                        true);

                    if (notifyRc != 0)
                    {
                        WriteLog("WARN: RegNotifyChangeKeyValue failed rc=" + notifyRc);
                        if (_stopEvent.WaitOne(2000))
                        {
                            break;
                        }
                        continue;
                    }

                    int signaled = WaitHandle.WaitAny(waitHandles);
                    if (signaled == 0)
                    {
                        break;
                    }

                    // Coalesce burst writes from Fn+Q / Vantage / powercfg / Control Panel.
                    if (_stopEvent.WaitOne(250))
                    {
                        break;
                    }

                    SafeEnforce("reg-power-change");
                }
            }
            catch (Exception ex)
            {
                WriteLog("ERROR: RegistryWatcherLoop exception: " + ex.Message);
            }
            finally
            {
                if (hKey != IntPtr.Zero)
                {
                    RegCloseKey(hKey);
                }
                regEvent.Dispose();
            }
        }

        private void SafeEnforce(string reason)
        {
            lock (_enforceLock)
            {
                try
                {
                    uint minPct = ReadConfiguredMinPercent();
                    EnforceAllSchemes(minPct, false, reason);
                }
                catch (Exception ex)
                {
                    WriteLog("ERROR: SafeEnforce(" + reason + ") exception: " + ex.Message);
                }
            }
        }

        private static uint ClampPercent(uint val)
        {
            if (val < MinAllowedPercent) return MinAllowedPercent;
            if (val > MaxAllowedPercent) return MaxAllowedPercent;
            return val;
        }

        private static uint ReadConfiguredMinPercent()
        {
            try
            {
                using (RegistryKey key = Registry.LocalMachine.OpenSubKey(ConfigRegSubKey, false))
                {
                    if (key != null)
                    {
                        object raw = key.GetValue("MinPercent");
                        if (raw != null)
                        {
                            uint parsed = Convert.ToUInt32(raw);
                            return ClampPercent(parsed);
                        }
                    }
                }
            }
            catch
            {
            }
            return DefaultMinPercent;
        }

        private static int EnforceAllSchemes(uint minPct, bool logNoop, string reason)
        {
            Guid subGroup = GUID_SUB_PROCESSOR;
            Guid setting = GUID_PROCTHROTTLEMIN;
            Guid activeScheme = GetActiveSchemeGuid();
            List<Guid> schemes = EnumerateSchemes();
            if (activeScheme != Guid.Empty && !schemes.Contains(activeScheme))
            {
                schemes.Add(activeScheme);
            }

            int updatedCount = 0;
            bool activeSchemeModified = false;

            foreach (Guid scheme in schemes)
            {
                Guid s = scheme;
                uint acVal = 0;
                uint dcVal = 0;
                uint rcAc = PowerReadACValueIndex(IntPtr.Zero, ref s, ref subGroup, ref setting, out acVal);
                uint rcDc = PowerReadDCValueIndex(IntPtr.Zero, ref s, ref subGroup, ref setting, out dcVal);

                bool modified = false;
                uint prevAc = acVal;
                uint prevDc = dcVal;

                if (rcAc != ERROR_SUCCESS || acVal < minPct)
                {
                    uint wAc = PowerWriteACValueIndex(IntPtr.Zero, ref s, ref subGroup, ref setting, minPct);
                    if (wAc == ERROR_SUCCESS)
                    {
                        modified = true;
                    }
                    else
                    {
                        WriteLog("WARN: PowerWriteACValueIndex(" + s + ") failed rc=" + wAc);
                    }
                }

                if (rcDc != ERROR_SUCCESS || dcVal < minPct)
                {
                    uint wDc = PowerWriteDCValueIndex(IntPtr.Zero, ref s, ref subGroup, ref setting, minPct);
                    if (wDc == ERROR_SUCCESS)
                    {
                        modified = true;
                    }
                    else
                    {
                        WriteLog("WARN: PowerWriteDCValueIndex(" + s + ") failed rc=" + wDc);
                    }
                }

                if (modified)
                {
                    updatedCount++;
                    if (s == activeScheme)
                    {
                        activeSchemeModified = true;
                    }
                    WriteLog("Restored (" + reason + ") scheme=" + s + " AC:" + prevAc + "->" + (prevAc < minPct ? minPct : prevAc) + "% DC:" + prevDc + "->" + (prevDc < minPct ? minPct : prevDc) + "%");
                }
            }

            if (activeSchemeModified && activeScheme != Guid.Empty)
            {
                Guid act = activeScheme;
                uint setRc = PowerSetActiveScheme(IntPtr.Zero, ref act);
                if (setRc != ERROR_SUCCESS)
                {
                    WriteLog("WARN: PowerSetActiveScheme(" + act + ") failed rc=" + setRc);
                }
            }
            else if (logNoop)
            {
                WriteLog("Checked (" + reason + "): all " + schemes.Count + " scheme(s) already >= " + minPct + "%");
            }

            return updatedCount;
        }

        private static int PrintAndVerifyStatus(uint minPct)
        {
            Guid subGroup = GUID_SUB_PROCESSOR;
            Guid setting = GUID_PROCTHROTTLEMIN;
            Guid active = GetActiveSchemeGuid();
            if (active == Guid.Empty)
            {
                Console.WriteLine("Unable to determine active power scheme.");
                return 2;
            }

            uint acVal = 0;
            uint dcVal = 0;
            uint rcAc = PowerReadACValueIndex(IntPtr.Zero, ref active, ref subGroup, ref setting, out acVal);
            uint rcDc = PowerReadDCValueIndex(IntPtr.Zero, ref active, ref subGroup, ref setting, out dcVal);

            Console.WriteLine("ActiveScheme=" + active + " AC=" + acVal + "% (rc=" + rcAc + ") DC=" + dcVal + "% (rc=" + rcDc + ") Target>=" + minPct + "%");
            if (rcAc != ERROR_SUCCESS || rcDc != ERROR_SUCCESS || acVal < minPct || dcVal < minPct)
            {
                return 1;
            }
            return 0;
        }

        private static Guid GetActiveSchemeGuid()
        {
            IntPtr ptr = IntPtr.Zero;
            uint rc = PowerGetActiveScheme(IntPtr.Zero, out ptr);
            if (rc != ERROR_SUCCESS || ptr == IntPtr.Zero)
            {
                return Guid.Empty;
            }
            try
            {
                return (Guid)Marshal.PtrToStructure(ptr, typeof(Guid));
            }
            finally
            {
                LocalFree(ptr);
            }
        }

        private static List<Guid> EnumerateSchemes()
        {
            List<Guid> list = new List<Guid>();
            uint index = 0;
            IntPtr buffer = Marshal.AllocHGlobal(16);
            try
            {
                while (true)
                {
                    uint size = 16;
                    uint rc = PowerEnumerate(IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, ACCESS_SCHEME, index, buffer, ref size);
                    if (rc == ERROR_NO_MORE_ITEMS)
                    {
                        break;
                    }
                    if (rc == ERROR_SUCCESS && size >= 16)
                    {
                        Guid g = (Guid)Marshal.PtrToStructure(buffer, typeof(Guid));
                        if (!list.Contains(g))
                        {
                            list.Add(g);
                        }
                    }
                    else
                    {
                        break;
                    }
                    index++;
                }
            }
            finally
            {
                Marshal.FreeHGlobal(buffer);
            }
            return list;
        }

        private static void WriteLog(string message)
        {
            try
            {
                Directory.CreateDirectory(LogDir);
                FileInfo fi = new FileInfo(LogFile);
                if (fi.Exists && fi.Length > MaxLogBytes)
                {
                    string oldFile = LogFile + ".old";
                    if (File.Exists(oldFile))
                    {
                        File.Delete(oldFile);
                    }
                    File.Move(LogFile, oldFile);
                }
                string line = "[" + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "] " + message + Environment.NewLine;
                File.AppendAllText(LogFile, line);
            }
            catch
            {
            }
        }
    }
}
