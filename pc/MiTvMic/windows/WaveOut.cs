using System;
using System.IO;
using System.Runtime.InteropServices;

namespace MiTvMic
{
    // 固定按 MMDevice 端点 ID 打开播放端，避免设备顺序变化导致 WinMM 数字设备号错位。
    sealed class WaveOut : IDisposable
    {
        const int Render = 0;
        const int Console = 0;
        const int ClsctxAll = 23;
        const uint AutoConvertPcm = 0x88000000; // AUTOCONVERTPCM | SRC_DEFAULT_QUALITY
        const long BufferDuration = 1000000;  // 100 ms, unit: 100 ns

        [StructLayout(LayoutKind.Sequential, Pack = 1)]
        struct WaveFormatEx
        {
            public ushort wFormatTag, nChannels;
            public uint nSamplesPerSec, nAvgBytesPerSec;
            public ushort nBlockAlign, wBitsPerSample, cbSize;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct PropertyKey
        {
            public Guid FormatId;
            public uint PropertyId;
        }

        [StructLayout(LayoutKind.Explicit, Size = 24)]
        struct PropVariant
        {
            [FieldOffset(0)] public ushort ValueType;
            [FieldOffset(8)] public IntPtr Pointer;
        }

        [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
        class MMDeviceEnumeratorCom { }

        [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IMMDeviceEnumerator
        {
            [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
            [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
            [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice device);
        }

        [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IMMDevice
        {
            [PreserveSig] int Activate(ref Guid iid, int clsContext, IntPtr activationParams,
                [MarshalAs(UnmanagedType.IUnknown)] out object iface);
            [PreserveSig] int OpenPropertyStore(int access, out IPropertyStore store);
            [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        }

        [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IPropertyStore
        {
            [PreserveSig] int GetCount(out uint count);
            [PreserveSig] int GetAt(uint index, out PropertyKey key);
            [PreserveSig] int GetValue(ref PropertyKey key, out PropVariant value);
        }

        [ComImport, Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IAudioClient
        {
            [PreserveSig] int Initialize(int shareMode, uint streamFlags, long bufferDuration,
                long periodicity, ref WaveFormatEx format, IntPtr sessionGuid);
            [PreserveSig] int GetBufferSize(out uint frames);
            [PreserveSig] int GetStreamLatency(out long latency);
            [PreserveSig] int GetCurrentPadding(out uint frames);
            [PreserveSig] int IsFormatSupported(int shareMode, ref WaveFormatEx format, out IntPtr closestMatch);
            [PreserveSig] int GetMixFormat(out IntPtr format);
            [PreserveSig] int GetDevicePeriod(out long defaultPeriod, out long minimumPeriod);
            [PreserveSig] int Start();
            [PreserveSig] int Stop();
            [PreserveSig] int Reset();
            [PreserveSig] int SetEventHandle(IntPtr eventHandle);
            [PreserveSig] int GetService(ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object service);
        }

        [ComImport, Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IAudioRenderClient
        {
            [PreserveSig] int GetBuffer(uint frames, out IntPtr data);
            [PreserveSig] int ReleaseBuffer(uint frames, uint flags);
        }

        [DllImport("ole32.dll")]
        static extern int PropVariantClear(ref PropVariant value);

        static readonly PropertyKey DeviceFriendlyName = new PropertyKey
        {
            FormatId = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"),
            PropertyId = 14
        };

        IAudioClient client;
        IAudioRenderClient render;
        readonly int blockAlign;
        readonly uint bufferFrames;
        bool started;

        public readonly string EndpointId;
        public readonly string EndpointName;

        static IOException Error(string action, int result)
        {
            Exception e = Marshal.GetExceptionForHR(result);
            string message = e != null && !string.IsNullOrEmpty(e.Message)
                ? e.Message
                : "0x" + result.ToString("X8");
            return new IOException(action + "失败：" + message);
        }

        static string FriendlyName(IMMDevice device)
        {
            IPropertyStore store = null;
            try
            {
                int hr = device.OpenPropertyStore(0, out store);
                if (hr != 0 || store == null) return "";
                PropertyKey key = DeviceFriendlyName;
                PropVariant value;
                hr = store.GetValue(ref key, out value);
                if (hr != 0) return "";
                try
                {
                    return value.ValueType == 31 && value.Pointer != IntPtr.Zero
                        ? Marshal.PtrToStringUni(value.Pointer) ?? ""
                        : "";
                }
                finally
                {
                    PropVariantClear(ref value);
                }
            }
            finally
            {
                if (store != null) Marshal.ReleaseComObject(store);
            }
        }

        public WaveOut(string endpointId, int rate, int channels, int bits)
        {
            if (rate <= 0 || channels <= 0 || bits <= 0 || bits % 8 != 0)
                throw new IOException("无效的音频格式：" + rate + " Hz " + channels + " 声道 " + bits + " 位");

            IMMDeviceEnumerator enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorCom();
            IMMDevice device = null;
            try
            {
                int hr;
                if (string.IsNullOrEmpty(endpointId))
                    hr = enumerator.GetDefaultAudioEndpoint(Render, Console, out device);
                else
                    hr = enumerator.GetDevice(endpointId, out device);
                if (hr != 0 || device == null) throw Error("打开播放端点", hr);

                string actualId;
                hr = device.GetId(out actualId);
                if (hr != 0) throw Error("读取播放端点 ID", hr);
                EndpointId = actualId;
                EndpointName = FriendlyName(device);
                if (EndpointName.Length == 0) EndpointName = actualId;

                Guid clientId = typeof(IAudioClient).GUID;
                object clientObject;
                hr = device.Activate(ref clientId, ClsctxAll, IntPtr.Zero, out clientObject);
                if (hr != 0 || clientObject == null) throw Error("创建 WASAPI 客户端", hr);
                client = (IAudioClient)clientObject;
            }
            finally
            {
                if (device != null) Marshal.ReleaseComObject(device);
                Marshal.ReleaseComObject(enumerator);
            }

            blockAlign = channels * bits / 8;
            WaveFormatEx format = new WaveFormatEx
            {
                wFormatTag = 1,
                nChannels = (ushort)channels,
                nSamplesPerSec = (uint)rate,
                nBlockAlign = (ushort)blockAlign,
                wBitsPerSample = (ushort)bits,
                nAvgBytesPerSec = (uint)(rate * blockAlign)
            };
            int result = client.Initialize(0, AutoConvertPcm, BufferDuration, 0, ref format, IntPtr.Zero);
            if (result != 0)
            {
                Marshal.ReleaseComObject(client);
                throw Error("初始化 WASAPI 播放", result);
            }

            result = client.GetBufferSize(out bufferFrames);
            if (result != 0) throw Error("读取 WASAPI 缓冲区", result);
            Guid renderId = typeof(IAudioRenderClient).GUID;
            object renderObject;
            result = client.GetService(ref renderId, out renderObject);
            if (result != 0 || renderObject == null) throw Error("获取 WASAPI 播放客户端", result);
            render = (IAudioRenderClient)renderObject;
            result = client.Start();
            if (result != 0) throw Error("启动 WASAPI 播放", result);
            started = true;
        }

        public void Write(byte[] data)
        {
            int offset = 0;
            while (offset < data.Length)
            {
                int bytes = Math.Min(data.Length - offset, (int)bufferFrames * blockAlign);
                uint frames = (uint)(bytes / blockAlign);
                if (frames == 0) return;

                uint padding;
                int result = client.GetCurrentPadding(out padding);
                if (result != 0) throw Error("读取 WASAPI 缓冲区状态", result);
                if (frames + padding > bufferFrames) return;

                IntPtr buffer;
                result = render.GetBuffer(frames, out buffer);
                if (result != 0) throw Error("获取 WASAPI 播放缓冲区", result);
                Marshal.Copy(data, offset, buffer, (int)frames * blockAlign);
                result = render.ReleaseBuffer(frames, 0);
                if (result != 0) throw Error("提交 WASAPI 播放数据", result);
                offset += bytes;
            }
        }

        public void Dispose()
        {
            IAudioClient active = client;
            IAudioRenderClient sink = render;
            client = null;
            render = null;
            if (started && active != null)
            {
                try { active.Stop(); } catch (Exception) { }
                started = false;
            }
            if (sink != null) Marshal.FinalReleaseComObject(sink);
            if (active != null) Marshal.FinalReleaseComObject(active);
        }
    }
}
