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
        private static readonly Guid GUID_PROCTHROTTLEMIN1 = new Guid("893dee8e-2bef-41e0-89c6-b55d0929964d");
        private static readonly Guid GUID_PROCTHROTTLEMIN2 = new Guid("893dee8e-2bef-41e0-89c6-b55d0929964e");
        private static readonly Guid GUID_CPMINCORES = new Guid("0cc5b647-c1df-4637-891a-dec35c318583");

        private static readonly Guid GUID_SUB_ENERGYSAVER = new Guid("de830923-a562-41af-a086-e3a2c6bad2da");
        private static readonly Guid GUID_ESBATTTHRESHOLD = new Guid("e69653ca-cf7f-4f05-aa73-cb833fa90ad4");
        private static readonly Guid GUID_ESPOLICY = new Guid("5c5bb349-ad29-4ee2-9d0b-2b25270f7a81");

        private static readonly Guid GUID_OVERLAY_BETTER_BATTERY = new Guid("961cc777-2547-4f9d-8174-7d86181b8a7a");
        private static readonly Guid GUID_OVERLAY_MAX_PERF = new Guid("ded574b5-45a0-4f42-8737-46345c09c238");
        private static readonly Guid GUID_OVERLAY_HIGH_PERF = new Guid("3af9b8d9-7c97-431d-ad78-34a8bfea439f");

        private static readonly Guid GUID_SUB_SLEEP = new Guid("238c9fa8-0aad-41ed-83f4-97be242c8f20");
        private static readonly Guid GUID_STANDBYIDLE = new Guid("29f6c1db-86da-48c5-9fdb-f2b67b1f44da");
        private static readonly Guid GUID_UNATTENDSLEEP = new Guid("7bc4a2f9-d8fc-4469-b07b-33eb785aaca0");
        private static readonly Guid GUID_ALLOWSTANDBY = new Guid("abfc2519-3608-4c2a-94ea-171b0ed546ab");

        private static readonly Guid GUID_SUB_VIDEO = new Guid("7516b95f-f776-4464-8c53-06167f40cc99");
        private static readonly Guid GUID_VIDEOIDLE = new Guid("3c0bc021-c8a8-4e07-a973-6b14cbcb2b7e");
        private static readonly Guid GUID_VIDEOCONLOCK = new Guid("8ec4b3a5-6868-48c2-be75-4f3044be88a7");

        private static readonly Guid GUID_SUB_BUTTONS = new Guid("4f971e89-eebd-4455-a8de-9e59040e7347");
        private static readonly Guid GUID_LIDACTION = new Guid("5ca83367-6e45-459f-a27b-476b1d01c936");
        private static readonly Guid GUID_PBUTTONACTION = new Guid("7648efa3-dd9c-4e3e-b566-50f929386280");
        private static readonly Guid GUID_SBUTTONACTION = new Guid("96996bc0-ad50-47ec-923b-6f41874dd9eb");
        private static readonly Guid GUID_UIBUTTON_ACTION = new Guid("a7066653-8d6c-40a8-910e-a1f54b84c7e5");

        private static readonly Guid GUID_SUB_BATTERY = new Guid("e73a048d-bf27-4f12-9731-8b2076e8891f");
        private static readonly Guid GUID_BATACTIONLOW = new Guid("d8742dcb-3e6a-4b3c-b3fe-374623cdcf06");
        private static readonly Guid GUID_BATACTIONCRIT = new Guid("637ea02f-bbcb-4015-8e2c-a1c7b9c0b546");

        private static readonly Guid GUID_POWERSCHEME_PERSONALITY = new Guid("245d8541-3943-4422-b025-13a784f679b7");
        private static readonly Guid GUID_ACDC_POWER_SOURCE = new Guid("5d3e9a59-e9d5-4b00-a6bd-ff34ff516548");
        private static readonly Guid GUID_POWER_SAVING_STATUS = new Guid("e00958c0-c213-4ace-ac77-fecced2eeea5");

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
        private static extern uint PowerGetEffectiveOverlayScheme(
            out Guid effectiveOverlayGuid);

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
        private IntPtr _energySaverRegHandle = IntPtr.Zero;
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
                bool guardSleep = ReadConfiguredBool("GuardModernStandby", true);
                bool guardCoreParking = ReadConfiguredBool("GuardCoreParking", true);
                bool guardEnergySaver = ReadConfiguredBool("GuardEnergySaver", true);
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
                    int changed = EnforceAllSchemes(target, guardSleep, guardCoreParking, guardEnergySaver, true, "cli-apply-once");
                    Console.WriteLine("Applied MinPercent=" + target + "% GuardModernStandby=" + guardSleep + " GuardCoreParking=" + guardCoreParking + " GuardEnergySaver=" + guardEnergySaver + " (schemes updated: " + changed + ")");
                    return 0;
                }

                if (cmd == "--check")
                {
                    return PrintAndVerifyStatus(target, guardSleep, guardCoreParking, guardEnergySaver);
                }
            }

            ServiceBase.Run(new LegionPowerGuardService());
            return 0;
        }

        protected override void OnStart(string[] args)
        {
            uint minPct = ReadConfiguredMinPercent();
            bool guardSleep = ReadConfiguredBool("GuardModernStandby", true);
            bool guardCoreParking = ReadConfiguredBool("GuardCoreParking", true);
            bool guardEnergySaver = ReadConfiguredBool("GuardEnergySaver", true);
            WriteLog("Service starting (MinPercent=" + minPct + "% GuardModernStandby=" + guardSleep + " GuardCoreParking=" + guardCoreParking + " GuardEnergySaver=" + guardEnergySaver + ")");

            SafeEnforce("startup");

            _pinnedCallback = new DeviceNotifyCallbackRoutine(OnPowerSettingNotification);
            RegisterNotification(GUID_POWERSCHEME_PERSONALITY, ref _personalityRegHandle, "POWERSCHEME_PERSONALITY");
            RegisterNotification(GUID_ACDC_POWER_SOURCE, ref _acdcRegHandle, "ACDC_POWER_SOURCE");
            RegisterNotification(GUID_POWER_SAVING_STATUS, ref _energySaverRegHandle, "POWER_SAVING_STATUS");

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
            UnregisterNotification(ref _energySaverRegHandle);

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
                    bool guardSleep = ReadConfiguredBool("GuardModernStandby", true);
                    bool guardCoreParking = ReadConfiguredBool("GuardCoreParking", true);
                    bool guardEnergySaver = ReadConfiguredBool("GuardEnergySaver", true);
                    EnforceAllSchemes(minPct, guardSleep, guardCoreParking, guardEnergySaver, false, reason);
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

        private static bool ReadConfiguredBool(string valueName, bool defaultValue)
        {
            try
            {
                using (RegistryKey key = Registry.LocalMachine.OpenSubKey(ConfigRegSubKey, false))
                {
                    if (key != null)
                    {
                        object raw = key.GetValue(valueName);
                        if (raw != null)
                        {
                            return Convert.ToUInt32(raw) != 0;
                        }
                    }
                }
            }
            catch
            {
            }
            return defaultValue;
        }

        private static bool EnforceFloorSetting(
            Guid scheme,
            Guid subGroup,
            Guid setting,
            uint minValue,
            bool writeWhenReadFails,
            string label,
            List<string> changes)
        {
            Guid s = scheme;
            Guid sg = subGroup;
            Guid st = setting;
            uint acVal = 0;
            uint dcVal = 0;
            uint rcAc = PowerReadACValueIndex(IntPtr.Zero, ref s, ref sg, ref st, out acVal);
            uint rcDc = PowerReadDCValueIndex(IntPtr.Zero, ref s, ref sg, ref st, out dcVal);
            bool modified = false;

            if ((writeWhenReadFails && rcAc != ERROR_SUCCESS) || (rcAc == ERROR_SUCCESS && acVal < minValue))
            {
                uint wAc = PowerWriteACValueIndex(IntPtr.Zero, ref s, ref sg, ref st, minValue);
                if (wAc == ERROR_SUCCESS)
                {
                    modified = true;
                    changes.Add(label + ".AC:" + acVal + "->" + minValue);
                }
                else
                {
                    WriteLog("WARN: PowerWriteACValueIndex(" + label + "," + s + ") failed rc=" + wAc);
                }
            }

            if ((writeWhenReadFails && rcDc != ERROR_SUCCESS) || (rcDc == ERROR_SUCCESS && dcVal < minValue))
            {
                uint wDc = PowerWriteDCValueIndex(IntPtr.Zero, ref s, ref sg, ref st, minValue);
                if (wDc == ERROR_SUCCESS)
                {
                    modified = true;
                    changes.Add(label + ".DC:" + dcVal + "->" + minValue);
                }
                else
                {
                    WriteLog("WARN: PowerWriteDCValueIndex(" + label + "," + s + ") failed rc=" + wDc);
                }
            }

            return modified;
        }

        private static bool EnforceExactSetting(
            Guid scheme,
            Guid subGroup,
            Guid setting,
            uint expectedValue,
            string label,
            List<string> changes)
        {
            Guid s = scheme;
            Guid sg = subGroup;
            Guid st = setting;
            uint acVal = 0;
            uint dcVal = 0;
            uint rcAc = PowerReadACValueIndex(IntPtr.Zero, ref s, ref sg, ref st, out acVal);
            uint rcDc = PowerReadDCValueIndex(IntPtr.Zero, ref s, ref sg, ref st, out dcVal);
            bool modified = false;

            if (rcAc == ERROR_SUCCESS && acVal != expectedValue)
            {
                uint wAc = PowerWriteACValueIndex(IntPtr.Zero, ref s, ref sg, ref st, expectedValue);
                if (wAc == ERROR_SUCCESS)
                {
                    modified = true;
                    changes.Add(label + ".AC:" + acVal + "->" + expectedValue);
                }
                else
                {
                    WriteLog("WARN: PowerWriteACValueIndex(" + label + "," + s + ") failed rc=" + wAc);
                }
            }

            if (rcDc == ERROR_SUCCESS && dcVal != expectedValue)
            {
                uint wDc = PowerWriteDCValueIndex(IntPtr.Zero, ref s, ref sg, ref st, expectedValue);
                if (wDc == ERROR_SUCCESS)
                {
                    modified = true;
                    changes.Add(label + ".DC:" + dcVal + "->" + expectedValue);
                }
                else
                {
                    WriteLog("WARN: PowerWriteDCValueIndex(" + label + "," + s + ") failed rc=" + wDc);
                }
            }

            return modified;
        }

        private static bool EnforceRemapSetting(
            Guid scheme,
            Guid subGroup,
            Guid setting,
            uint badVal1,
            bool hasBadVal2,
            uint badVal2,
            uint targetValue,
            string label,
            List<string> changes)
        {
            Guid s = scheme;
            Guid sg = subGroup;
            Guid st = setting;
            uint acVal = 0;
            uint dcVal = 0;
            uint rcAc = PowerReadACValueIndex(IntPtr.Zero, ref s, ref sg, ref st, out acVal);
            uint rcDc = PowerReadDCValueIndex(IntPtr.Zero, ref s, ref sg, ref st, out dcVal);
            bool modified = false;

            if (rcAc == ERROR_SUCCESS && (acVal == badVal1 || (hasBadVal2 && acVal == badVal2)))
            {
                uint wAc = PowerWriteACValueIndex(IntPtr.Zero, ref s, ref sg, ref st, targetValue);
                if (wAc == ERROR_SUCCESS)
                {
                    modified = true;
                    changes.Add(label + ".AC:" + acVal + "->" + targetValue);
                }
                else
                {
                    WriteLog("WARN: PowerWriteACValueIndex(" + label + "," + s + ") failed rc=" + wAc);
                }
            }

            if (rcDc == ERROR_SUCCESS && (dcVal == badVal1 || (hasBadVal2 && dcVal == badVal2)))
            {
                uint wDc = PowerWriteDCValueIndex(IntPtr.Zero, ref s, ref sg, ref st, targetValue);
                if (wDc == ERROR_SUCCESS)
                {
                    modified = true;
                    changes.Add(label + ".DC:" + dcVal + "->" + targetValue);
                }
                else
                {
                    WriteLog("WARN: PowerWriteDCValueIndex(" + label + "," + s + ") failed rc=" + wDc);
                }
            }

            return modified;
        }

        private static int EnforceAllSchemes(uint minPct, bool guardSleep, bool guardCoreParking, bool guardEnergySaver, bool logNoop, string reason)
        {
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
                List<string> changes = new List<string>();

                EnforceFloorSetting(scheme, GUID_SUB_PROCESSOR, GUID_PROCTHROTTLEMIN, minPct, true, "PROCTHROTTLEMIN", changes);
                EnforceFloorSetting(scheme, GUID_SUB_PROCESSOR, GUID_PROCTHROTTLEMIN1, minPct, false, "PROCTHROTTLEMIN1", changes);
                EnforceFloorSetting(scheme, GUID_SUB_PROCESSOR, GUID_PROCTHROTTLEMIN2, minPct, false, "PROCTHROTTLEMIN2", changes);

                if (guardCoreParking)
                {
                    EnforceFloorSetting(scheme, GUID_SUB_PROCESSOR, GUID_CPMINCORES, 100, false, "CPMINCORES", changes);
                }

                if (guardEnergySaver)
                {
                    EnforceExactSetting(scheme, GUID_SUB_ENERGYSAVER, GUID_ESBATTTHRESHOLD, 0, "ESBATTTHRESHOLD", changes);
                    EnforceExactSetting(scheme, GUID_SUB_ENERGYSAVER, GUID_ESPOLICY, 0, "ESPOLICY", changes);
                }

                if (guardSleep)
                {
                    EnforceExactSetting(scheme, GUID_SUB_SLEEP, GUID_STANDBYIDLE, 0, "STANDBYIDLE", changes);
                    EnforceExactSetting(scheme, GUID_SUB_SLEEP, GUID_UNATTENDSLEEP, 0, "UNATTENDSLEEP", changes);
                    EnforceExactSetting(scheme, GUID_SUB_SLEEP, GUID_ALLOWSTANDBY, 0, "ALLOWSTANDBY", changes);
                    EnforceExactSetting(scheme, GUID_SUB_VIDEO, GUID_VIDEOIDLE, 0, "VIDEOIDLE", changes);
                    EnforceExactSetting(scheme, GUID_SUB_VIDEO, GUID_VIDEOCONLOCK, 0, "VIDEOCONLOCK", changes);

                    // Remap Sleep actions to Hibernate only; preserve Do Nothing (0) and Shut Down (3).
                    EnforceRemapSetting(scheme, GUID_SUB_BUTTONS, GUID_LIDACTION, 1, false, 0, 2, "LIDACTION", changes);
                    EnforceRemapSetting(scheme, GUID_SUB_BUTTONS, GUID_PBUTTONACTION, 1, false, 0, 2, "PBUTTONACTION", changes);
                    EnforceRemapSetting(scheme, GUID_SUB_BUTTONS, GUID_SBUTTONACTION, 1, false, 0, 2, "SBUTTONACTION", changes);
                    EnforceRemapSetting(scheme, GUID_SUB_BUTTONS, GUID_UIBUTTON_ACTION, 0, false, 0, 1, "UIBUTTON_ACTION", changes);
                    EnforceRemapSetting(scheme, GUID_SUB_BATTERY, GUID_BATACTIONLOW, 1, false, 0, 2, "BATACTIONLOW", changes);
                    EnforceRemapSetting(scheme, GUID_SUB_BATTERY, GUID_BATACTIONCRIT, 0, true, 1, 2, "BATACTIONCRIT", changes);
                }

                if (changes.Count > 0)
                {
                    updatedCount++;
                    if (scheme == activeScheme)
                    {
                        activeSchemeModified = true;
                    }
                    WriteLog("Restored (" + reason + ") scheme=" + scheme + " " + string.Join(" ", changes.ToArray()));
                }
            }

            // Guard Windows 11 Power Mode overlay schemes (not returned by PowerEnumerate).
            if (guardEnergySaver)
            {
                Guid[] overlays = new Guid[] { GUID_OVERLAY_BETTER_BATTERY, GUID_OVERLAY_MAX_PERF, GUID_OVERLAY_HIGH_PERF };
                foreach (Guid ov in overlays)
                {
                    List<string> ovChanges = new List<string>();
                    EnforceFloorSetting(ov, GUID_SUB_PROCESSOR, GUID_PROCTHROTTLEMIN, minPct, false, "PROCTHROTTLEMIN", ovChanges);
                    EnforceFloorSetting(ov, GUID_SUB_PROCESSOR, GUID_PROCTHROTTLEMIN1, minPct, false, "PROCTHROTTLEMIN1", ovChanges);
                    EnforceFloorSetting(ov, GUID_SUB_PROCESSOR, GUID_PROCTHROTTLEMIN2, minPct, false, "PROCTHROTTLEMIN2", ovChanges);
                    if (guardCoreParking)
                    {
                        EnforceFloorSetting(ov, GUID_SUB_PROCESSOR, GUID_CPMINCORES, 100, false, "CPMINCORES", ovChanges);
                    }
                    if (ovChanges.Count > 0)
                    {
                        updatedCount++;
                        activeSchemeModified = true;
                        WriteLog("Restored (" + reason + ") overlay=" + ov + " " + string.Join(" ", ovChanges.ToArray()));
                    }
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
                WriteLog("Checked (" + reason + "): all " + schemes.Count + " scheme(s) + overlays compliant (MinPercent=" + minPct + "%, GuardModernStandby=" + guardSleep + ", GuardCoreParking=" + guardCoreParking + ", GuardEnergySaver=" + guardEnergySaver + ")");
            }

            return updatedCount;
        }

        private static bool CheckSetting(Guid active, Guid subGroup, Guid setting, string label, out uint acVal, out uint dcVal, out uint rcAc, out uint rcDc)
        {
            Guid s = active;
            Guid sg = subGroup;
            Guid st = setting;
            rcAc = PowerReadACValueIndex(IntPtr.Zero, ref s, ref sg, ref st, out acVal);
            rcDc = PowerReadDCValueIndex(IntPtr.Zero, ref s, ref sg, ref st, out dcVal);
            Console.WriteLine(label + " AC=" + acVal + " (rc=" + rcAc + ") DC=" + dcVal + " (rc=" + rcDc + ")");
            return rcAc == ERROR_SUCCESS && rcDc == ERROR_SUCCESS;
        }

        private static int PrintAndVerifyStatus(uint minPct, bool guardSleep, bool guardCoreParking, bool guardEnergySaver)
        {
            Guid active = GetActiveSchemeGuid();
            if (active == Guid.Empty)
            {
                Console.WriteLine("Unable to determine active power scheme.");
                return 2;
            }

            Console.WriteLine("ActiveScheme=" + active + " TargetMin>=" + minPct + "% GuardModernStandby=" + guardSleep + " GuardCoreParking=" + guardCoreParking + " GuardEnergySaver=" + guardEnergySaver);
            bool ok = true;
            uint ac, dc, rcAc, rcDc;

            if (!CheckSetting(active, GUID_SUB_PROCESSOR, GUID_PROCTHROTTLEMIN, "PROCTHROTTLEMIN", out ac, out dc, out rcAc, out rcDc) ||
                ac < minPct || dc < minPct)
            {
                ok = false;
            }

            if (guardCoreParking)
            {
                CheckSetting(active, GUID_SUB_PROCESSOR, GUID_CPMINCORES, "CPMINCORES", out ac, out dc, out rcAc, out rcDc);
                if ((rcAc == ERROR_SUCCESS && ac < 100) || (rcDc == ERROR_SUCCESS && dc < 100))
                {
                    ok = false;
                }
            }

            if (guardEnergySaver)
            {
                CheckSetting(active, GUID_SUB_ENERGYSAVER, GUID_ESBATTTHRESHOLD, "ESBATTTHRESHOLD", out ac, out dc, out rcAc, out rcDc);
                if ((rcAc == ERROR_SUCCESS && ac != 0) || (rcDc == ERROR_SUCCESS && dc != 0))
                {
                    ok = false;
                }

                CheckSetting(active, GUID_SUB_ENERGYSAVER, GUID_ESPOLICY, "ESPOLICY", out ac, out dc, out rcAc, out rcDc);
                if ((rcAc == ERROR_SUCCESS && ac != 0) || (rcDc == ERROR_SUCCESS && dc != 0))
                {
                    ok = false;
                }

                Guid effOv = Guid.Empty;
                try
                {
                    uint ovRc = PowerGetEffectiveOverlayScheme(out effOv);
                    Console.WriteLine("EffectiveOverlay=" + effOv + " (rc=" + ovRc + ")");
                }
                catch
                {
                    Console.WriteLine("EffectiveOverlay=unavailable");
                }

                CheckSetting(GUID_OVERLAY_BETTER_BATTERY, GUID_SUB_PROCESSOR, GUID_PROCTHROTTLEMIN, "OVERLAY_961CC777.PROCTHROTTLEMIN", out ac, out dc, out rcAc, out rcDc);
                if ((rcAc == ERROR_SUCCESS && ac < minPct) || (rcDc == ERROR_SUCCESS && dc < minPct))
                {
                    ok = false;
                }

                if (guardCoreParking)
                {
                    CheckSetting(GUID_OVERLAY_BETTER_BATTERY, GUID_SUB_PROCESSOR, GUID_CPMINCORES, "OVERLAY_961CC777.CPMINCORES", out ac, out dc, out rcAc, out rcDc);
                    if ((rcAc == ERROR_SUCCESS && ac < 100) || (rcDc == ERROR_SUCCESS && dc < 100))
                    {
                        ok = false;
                    }
                }
            }

            if (guardSleep)
            {
                Guid[] zSub = new Guid[] { GUID_SUB_SLEEP, GUID_SUB_SLEEP, GUID_SUB_SLEEP, GUID_SUB_VIDEO, GUID_SUB_VIDEO };
                Guid[] zSet = new Guid[] { GUID_STANDBYIDLE, GUID_UNATTENDSLEEP, GUID_ALLOWSTANDBY, GUID_VIDEOIDLE, GUID_VIDEOCONLOCK };
                string[] zLbl = new string[] { "STANDBYIDLE", "UNATTENDSLEEP", "ALLOWSTANDBY", "VIDEOIDLE", "VIDEOCONLOCK" };
                for (int i = 0; i < zSet.Length; i++)
                {
                    CheckSetting(active, zSub[i], zSet[i], zLbl[i], out ac, out dc, out rcAc, out rcDc);
                    if ((rcAc == ERROR_SUCCESS && ac != 0) || (rcDc == ERROR_SUCCESS && dc != 0))
                    {
                        ok = false;
                    }
                }

                CheckSetting(active, GUID_SUB_BUTTONS, GUID_LIDACTION, "LIDACTION", out ac, out dc, out rcAc, out rcDc);
                if ((rcAc == ERROR_SUCCESS && ac == 1) || (rcDc == ERROR_SUCCESS && dc == 1)) ok = false;

                CheckSetting(active, GUID_SUB_BUTTONS, GUID_PBUTTONACTION, "PBUTTONACTION", out ac, out dc, out rcAc, out rcDc);
                if ((rcAc == ERROR_SUCCESS && ac == 1) || (rcDc == ERROR_SUCCESS && dc == 1)) ok = false;

                CheckSetting(active, GUID_SUB_BUTTONS, GUID_SBUTTONACTION, "SBUTTONACTION", out ac, out dc, out rcAc, out rcDc);
                if ((rcAc == ERROR_SUCCESS && ac == 1) || (rcDc == ERROR_SUCCESS && dc == 1)) ok = false;

                CheckSetting(active, GUID_SUB_BUTTONS, GUID_UIBUTTON_ACTION, "UIBUTTON_ACTION", out ac, out dc, out rcAc, out rcDc);
                if ((rcAc == ERROR_SUCCESS && ac == 0) || (rcDc == ERROR_SUCCESS && dc == 0)) ok = false;

                CheckSetting(active, GUID_SUB_BATTERY, GUID_BATACTIONLOW, "BATACTIONLOW", out ac, out dc, out rcAc, out rcDc);
                if ((rcAc == ERROR_SUCCESS && ac == 1) || (rcDc == ERROR_SUCCESS && dc == 1)) ok = false;

                CheckSetting(active, GUID_SUB_BATTERY, GUID_BATACTIONCRIT, "BATACTIONCRIT", out ac, out dc, out rcAc, out rcDc);
                if ((rcAc == ERROR_SUCCESS && (ac == 0 || ac == 1)) || (rcDc == ERROR_SUCCESS && (dc == 0 || dc == 1))) ok = false;
            }

            return ok ? 0 : 1;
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
