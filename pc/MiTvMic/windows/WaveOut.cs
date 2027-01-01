using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace MiTvMic
{
    sealed class WaveOutException : IOException
    {
        public WaveOutException(string message) : base(message) { }
    }

    sealed class WaveOut : IDisposable
    {
        const int Mapper = -1;

        // DRV_QUERYFUNCTIONINSTANCEID / ...SIZE：取 winmm 设备对应的 MMDevice 端点 ID
        const uint QueryEndpointId = 0x811;
        const uint QueryEndpointIdSize = 0x812;

        const int Buffers = 6;
        const uint WhdrDone = 1;

        [StructLayout(LayoutKind.Sequential)]
        struct WaveFormatEx
        {
            public ushort wFormatTag, nChannels;
            public uint nSamplesPerSec, nAvgBytesPerSec;
            public ushort nBlockAlign, wBitsPerSample, cbSize;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct WaveHdr
        {
            public IntPtr lpData;
            public uint dwBufferLength, dwBytesRecorded;
            public IntPtr dwUser;
            public uint dwFlags, dwLoops;
            public IntPtr lpNext, reserved;
        }

        [DllImport("winmm.dll")] static extern int waveOutOpen(out IntPtr h, int id, ref WaveFormatEx f, IntPtr cb, IntPtr inst, int flags);
        [DllImport("winmm.dll")] static extern int waveOutClose(IntPtr h);
        [DllImport("winmm.dll")] static extern int waveOutReset(IntPtr h);
        [DllImport("winmm.dll")] static extern int waveOutPrepareHeader(IntPtr h, IntPtr hdr, int size);
        [DllImport("winmm.dll")] static extern int waveOutUnprepareHeader(IntPtr h, IntPtr hdr, int size);
        [DllImport("winmm.dll")] static extern int waveOutWrite(IntPtr h, IntPtr hdr, int size);
        [DllImport("winmm.dll")] static extern int waveOutGetNumDevs();
        [DllImport("winmm.dll")] static extern int waveOutMessage(IntPtr id, uint msg, out IntPtr size, IntPtr unused);
        [DllImport("winmm.dll", CharSet = CharSet.Unicode)] static extern int waveOutMessage(IntPtr id, uint msg, StringBuilder text, IntPtr size);

        static readonly int HdrSize = Marshal.SizeOf(typeof(WaveHdr));
        static readonly int FlagsOffset = (int)Marshal.OffsetOf(typeof(WaveHdr), "dwFlags");

        // winmm 设备号会随设备增减变化，打开前按端点 ID 找回当前设备号；空 ID 表示系统默认播放端
        static int Resolve(string endpointId)
        {
            if (string.IsNullOrEmpty(endpointId)) return Mapper;
            int n = waveOutGetNumDevs();
            for (int i = 0; i < n; i++)
            {
                IntPtr size;
                if (waveOutMessage((IntPtr)i, QueryEndpointIdSize, out size, IntPtr.Zero) != 0) continue;
                StringBuilder id = new StringBuilder((int)size / 2);
                if (waveOutMessage((IntPtr)i, QueryEndpointId, id, size) != 0) continue;
                if (id.ToString().Equals(endpointId, StringComparison.OrdinalIgnoreCase)) return i;
            }
            throw new WaveOutException("播放端点当前不可用：" + endpointId);
        }

        IntPtr handle;
        readonly IntPtr[] hdrs = new IntPtr[Buffers];
        readonly IntPtr[] data = new IntPtr[Buffers];
        readonly int bufSize;
        int next, prepared;

        public WaveOut(string endpointId, int rate, int channels, int bits)
        {
            WaveFormatEx f = new WaveFormatEx();
            f.wFormatTag = 1;
            f.nChannels = (ushort)channels;
            f.nSamplesPerSec = (uint)rate;
            f.wBitsPerSample = (ushort)bits;
            f.nBlockAlign = (ushort)(channels * bits / 8);
            f.nAvgBytesPerSec = (uint)(rate * f.nBlockAlign);
            int rc = waveOutOpen(out handle, Resolve(endpointId), ref f, IntPtr.Zero, IntPtr.Zero, 0);
            if (rc != 0) throw new WaveOutException("waveOutOpen 失败：" + rc);
            bufSize = rate / 50 * f.nBlockAlign;
            // 构造失败时调用方的 using 尚未生效，回收已经打开的设备和部分缓冲区。
            try { PrepareBuffers(); }
            catch
            {
                Dispose();
                throw;
            }
        }

        void PrepareBuffers()
        {
            for (int i = 0; i < Buffers; i++)
            {
                data[i] = Marshal.AllocHGlobal(bufSize);
                hdrs[i] = Marshal.AllocHGlobal(HdrSize);
                WaveHdr h = new WaveHdr();
                h.lpData = data[i];
                h.dwBufferLength = (uint)bufSize;
                Marshal.StructureToPtr(h, hdrs[i], false);
                int rc = waveOutPrepareHeader(handle, hdrs[i], HdrSize);
                if (rc != 0) throw new WaveOutException("waveOutPrepareHeader 失败：" + rc);
                prepared++;
                // 标成「已播完」，第一轮写入才不会被当成缓冲全满
                Marshal.WriteInt32(hdrs[i], FlagsOffset, Marshal.ReadInt32(hdrs[i], FlagsOffset) | (int)WhdrDone);
            }
        }

        public void Write(byte[] b)
        {
            IntPtr hdr = hdrs[next];
            // 缓冲全满说明声卡消费慢于网络，丢掉这块以免延迟越积越大
            if ((Marshal.ReadInt32(hdr, FlagsOffset) & WhdrDone) == 0) return;
            Marshal.Copy(b, 0, data[next], Math.Min(b.Length, bufSize));
            int rc = waveOutWrite(handle, hdr, HdrSize);
            if (rc != 0) throw new WaveOutException("waveOutWrite 失败：" + rc);
            next = (next + 1) % Buffers;
        }

        public void Dispose()
        {
            if (handle == IntPtr.Zero) return;
            waveOutReset(handle);
            for (int i = 0; i < Buffers; i++)
            {
                if (i < prepared) waveOutUnprepareHeader(handle, hdrs[i], HdrSize);
                Marshal.FreeHGlobal(hdrs[i]);
                Marshal.FreeHGlobal(data[i]);
            }
            waveOutClose(handle);
            handle = IntPtr.Zero;
        }
    }
}
