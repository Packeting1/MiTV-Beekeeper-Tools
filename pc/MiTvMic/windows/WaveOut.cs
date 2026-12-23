using System;
using System.IO;
using System.Runtime.InteropServices;

namespace MiTvMic
{
    // WASAPI 共享模式播放。按端点 ID 打开，不受播放设备序号变化影响
    sealed class WaveOut : IDisposable
    {
        const int Render = 0;                       // eRender
        const int ConsoleRole = 0;                  // eConsole
        const int ClsctxAll = 23;
        const uint AutoConvertPcm = 0x88000000;     // AUTOCONVERTPCM | SRC_DEFAULT_QUALITY
        const long BufferDuration = 1200000;        // 120 ms，单位 100 ns

        [StructLayout(LayoutKind.Sequential)]
        struct WaveFormatEx
        {
            public ushort wFormatTag, nChannels;
            public uint nSamplesPerSec, nAvgBytesPerSec;
            public ushort nBlockAlign, wBitsPerSample, cbSize;
        }

        [ComImport, Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IAudioClient
        {
            void Initialize(int shareMode, uint streamFlags, long bufferDuration, long periodicity,
                ref WaveFormatEx format, IntPtr sessionGuid);
            void GetBufferSize(out uint frames);
            void GetStreamLatency();
            void GetCurrentPadding(out uint frames);
            void IsFormatSupported();
            void GetMixFormat();
            void GetDevicePeriod();
            void Start();
            void Stop();
            void Reset();
            void SetEventHandle();
            void GetService(ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object service);
        }

        [ComImport, Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IAudioRenderClient
        {
            void GetBuffer(uint frames, out IntPtr data);
            void ReleaseBuffer(uint frames, uint flags);
        }

        readonly IMMDeviceEnumerator devices = (IMMDeviceEnumerator)new MMDeviceEnumeratorCom();
        readonly string endpointId;     // 空表示跟随系统默认播放端
        WaveFormatEx format;
        IAudioClient client;
        IAudioRenderClient render;
        uint bufferFrames;
        string openedId;
        int checkedAt;

        public WaveOut(string endpointId, int rate, int channels, int bits)
        {
            this.endpointId = endpointId;
            format.wFormatTag = 1;
            format.nChannels = (ushort)channels;
            format.nSamplesPerSec = (uint)rate;
            format.wBitsPerSample = (ushort)bits;
            format.nBlockAlign = (ushort)(channels * bits / 8);
            format.nAvgBytesPerSec = (uint)(rate * format.nBlockAlign);
            Open();
        }

        void Open()
        {
            try
            {
                openedId = endpointId.Length > 0 ? endpointId : CoreAudio.DefaultId(devices, Render, ConsoleRole);
                IMMDevice device;
                devices.GetDevice(openedId, out device);
                Guid iid = typeof(IAudioClient).GUID;
                object service;
                device.Activate(ref iid, ClsctxAll, IntPtr.Zero, out service);
                Marshal.ReleaseComObject(device);
                client = (IAudioClient)service;
                client.Initialize(0, AutoConvertPcm, BufferDuration, 0, ref format, IntPtr.Zero);
                client.GetBufferSize(out bufferFrames);
                iid = typeof(IAudioRenderClient).GUID;
                client.GetService(ref iid, out service);
                render = (IAudioRenderClient)service;
                client.Start();
                checkedAt = Environment.TickCount;
            }
            catch (Exception e)
            {
                Close();
                throw Failure("打开声卡", e);
            }
        }

        // 异常正文可能与错误码对不上（实测不存在的设备报 Not implemented），只记 HRESULT
        static IOException Failure(string action, Exception e)
        {
            return new IOException(action + "失败：0x" + e.HResult.ToString("X8"), e);
        }

        public void Write(byte[] data)
        {
            // WASAPI 的流不会自己跟着默认设备走。查一次默认设备要几毫秒，所以每秒只查一次
            if (endpointId.Length == 0 && Environment.TickCount - checkedAt >= 1000)
            {
                checkedAt = Environment.TickCount;
                if (CoreAudio.DefaultId(devices, Render, ConsoleRole) != openedId)
                {
                    Close();
                    Open();
                }
            }
            try
            {
                uint frames = (uint)(data.Length / format.nBlockAlign);
                uint padding;
                client.GetCurrentPadding(out padding);
                // 缓冲放不下说明声卡消费慢于网络，丢掉这块以免延迟越积越大
                if (padding + frames > bufferFrames) return;
                IntPtr buffer;
                render.GetBuffer(frames, out buffer);
                Marshal.Copy(data, 0, buffer, (int)frames * format.nBlockAlign);
                render.ReleaseBuffer(frames, 0);
            }
            catch (COMException e)
            {
                throw Failure("声卡播放", e);
            }
        }

        // 释放最后一个引用即停止播放，设备已失效时也不会抛异常
        void Close()
        {
            if (render != null) Marshal.ReleaseComObject(render);
            if (client != null) Marshal.ReleaseComObject(client);
            render = null;
            client = null;
        }

        public void Dispose()
        {
            Close();
        }
    }
}
