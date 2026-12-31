using System;

namespace MiTvMic
{
    // 每条连接单独计数。按实际收到的 PCM 帧数判断，网络等待时间不计入静音。
    sealed class PcmSilence
    {
        readonly int threshold, frameBytes;
        int zeroFrames;

        public PcmSilence(int rate, int frameBytes)
        {
            threshold = 5 * rate;
            this.frameBytes = frameBytes;
        }

        // ReadFully 每次返回完整帧。任何声道非零都中断连续计数，只保留块尾的完整零帧。
        public bool Update(byte[] pcm)
        {
            int end = pcm.Length;
            while (end > 0 && pcm[end - 1] == 0) end--;
            int trailing = (pcm.Length - end) / frameBytes;
            zeroFrames = Math.Min(threshold, (end == 0 ? zeroFrames : 0) + trailing);
            return zeroFrames == threshold;
        }
    }
}
