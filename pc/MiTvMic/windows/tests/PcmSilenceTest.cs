// 在 windows 目录运行 build.py 后，用 .NET Framework 的 csc 编译，无需电视或声卡。
// csc /nologo /out:dist\PcmSilenceTest.exe PcmSilence.cs tests\PcmSilenceTest.cs
// .\dist\PcmSilenceTest.exe
using System;

namespace MiTvMic
{
    static class PcmSilenceTest
    {
        static void Check(bool ok, string name)
        {
            if (!ok) throw new Exception(name);
        }

        static void Test(int rate, int channels, int bits)
        {
            int size = channels * bits / 8;
            PcmSilence s = new PcmSilence(rate, size);
            byte[] block = new byte[rate / 50 * size];
            int left = 5 * rate;
            while (left > block.Length / size)
            {
                Check(!s.Update(block), "early warning");
                left -= block.Length / size;
            }
            Check(!s.Update(new byte[(left - 1) * size]), "one frame short");
            Check(s.Update(new byte[size]), "five seconds");
            Check(s.Update(block), "sustained silence");

            // 非零字节在倒数第二帧最前面或最后面，整块都只有一帧尾零。
            foreach (int offset in new[] { 0, size - 1 })
            {
                byte[] mixed = new byte[3 * size];
                mixed[size + offset] = 1;
                Check(!s.Update(mixed), "recovery");
                Check(!s.Update(new byte[(5 * rate - 2) * size]), "partial frame counted");
                Check(s.Update(new byte[size]), "lost trailing zero frame");
            }
            Check(!new PcmSilence(rate, size).Update(block), "reconnected");
        }

        public static void Main()
        {
            Test(48000, 1, 16);
            Test(11025, 2, 24);
            Test(44100, 2, 32);
            Console.WriteLine("PASS PcmSilence");
        }
    }
}
