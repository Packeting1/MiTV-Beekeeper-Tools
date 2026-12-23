using System;
using System.Runtime.InteropServices;

namespace MiTvMic
{
    // MMDevice 的 COM 声明。方法按虚表顺序排列，不调用的只占位
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    class MMDeviceEnumeratorCom { }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator
    {
        void EnumAudioEndpoints();
        [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
        void GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice device);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice
    {
        void Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object iface);
        void OpenPropertyStore();
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
    }

    static class CoreAudio
    {
        // 当前默认端点的 ID，没有默认设备时为空串
        public static string DefaultId(IMMDeviceEnumerator en, int dataFlow, int role)
        {
            IMMDevice d;
            if (en.GetDefaultAudioEndpoint(dataFlow, role, out d) != 0 || d == null) return "";
            try
            {
                string id;
                return d.GetId(out id) == 0 && id != null ? id : "";
            }
            finally
            {
                Marshal.ReleaseComObject(d);
            }
        }
    }
}
