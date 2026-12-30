using System.Text.Json;

namespace WinAssistant;
// Live mono PCM at 16 kHz. Only recorded packets may enter the anonymous session spool.
internal sealed class SessionAudio
{
    record Block(int Start, int Count, short[]? Samples, long Offset)
    {
        internal int End => Start + Count;
    }

    readonly Dictionary<string, List<Block>> tracks = new();
    readonly object gate = new();
    FileStream? spool;
    long origin;
    int latest;
    bool recording;
    volatile bool enabled, active;
    internal int Minutes = 10;
    internal string Session { get; private set; } = "";

    internal string[] Outputs = [];
    internal bool Enabled
    {
        set
        {
            lock (gate)
            {
                enabled = value;
                if (!enabled)
                    Clear();
            }
        }
    }

    internal bool Recording
    {
        set
        {
            lock (gate)
                recording = value;
        }
    }

    internal void Begin(bool record)
    {
        lock (gate)
        {
            Clear();
            recording = record;
            active = true;
            origin = 0;
            Outputs = [];
        }
    }

    internal void Stop()
    {
        lock (gate)
            active = false;
    }

    internal void Clear()
    {
        lock (gate)
        {
            Session = Guid.NewGuid().ToString("N");
            tracks.Clear();
            latest = 0;
            spool?.Dispose();
            spool = null;
        }
    }

    internal void Push(string track, ReadOnlySpan<float> samples, int rate)
    {
        if (!enabled || !active || rate < 8000 || samples.IsEmpty)
            return;
        var key = Session;
        bool retain;
        lock (gate)
            retain = recording;
        int count = (int)((long)samples.Length * 16000 / rate);
        if (count == 0)
            return;
        var pcm = new short[count];
        for (int i = 0; i < count; i++)
        {
            int from = (int)((long)i * rate / 16000), to = Math.Max(from + 1, (int)((long)(i + 1) * rate / 16000));
            float total = 0;
            for (int j = from; j < to; j++)
                total += samples[j];
            pcm[i] = (short)(Math.Clamp(total / (to - from), -1, 1) * 32767);
        }

        lock (gate)
        {
            if (!enabled || !active || key != Session)
                return;
            var now = Environment.TickCount64;
            if (origin == 0)
                origin = now - count / 16;
            if (!tracks.TryGetValue(track, out var list))
                tracks[track] = list = new();
            int cursor = list.Count == 0 ? 0 : list[^1].End;
            int start = Math.Max(cursor, (int)((now - origin) * 16) - count);
            if (start - cursor < 1280)
                start = cursor;
            long offset = -1;
            if (retain && recording)
            {
                try
                {
                    spool ??= new FileStream(Path.Combine(Path.GetTempPath(), Path.GetRandomFileName()), FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None, 4096, FileOptions.DeleteOnClose);
                    long next = spool.Length;
                    spool.Position = next;
                    spool.Write(System.Runtime.InteropServices.MemoryMarshal.AsBytes(pcm.AsSpan()));
                    offset = next;
                }
                catch (IOException)
                {
                }
                catch (UnauthorizedAccessException)
                {
                }
            }

            list.Add(new(start, count, offset < 0 ? pcm : null, offset));
            latest = Math.Max(latest, start + count);
            if (list.Count % 64 == 0)
                Trim(list);
        }
    }

    void Trim(List<Block> list) => list.RemoveAll(b => b.Samples != null && b.End <= latest - Minutes * 960000);
    internal object Status()
    {
        lock (gate)
        {
            var ranges = new Dictionary<string, List<int[]>>();
            foreach (var (name, blocks) in tracks)
            {
                Trim(blocks);
                var intervals = ranges[name] = new();
                foreach (var b in blocks)
                {
                    if (intervals.Count > 0 && intervals[^1][1] == b.Start / 16)
                        intervals[^1][1] = b.End / 16;
                    else
                        intervals.Add([(b.Start + 15) / 16, b.End / 16]);
                }
            }

            return new
            {
                session = Session,
                duration_ms = latest / 16,
                outputs = Outputs,
                ranges,
                mix = "union of system and mic"
            };
        }
    }

    internal byte[]? Clip(JsonElement args)
    {
        var track = args.GetProperty("track").GetString();
        int start = checked(args.GetProperty("start_ms").GetInt32() * 16), end = checked(args.GetProperty("end_ms").GetInt32() * 16);
        if (start < 0 || end <= start || end - start > 960000)
            return null;
        if (string.IsNullOrEmpty(track)) return null;
        var sum = new int[end - start];
        var n = new byte[end - start];
        lock (gate)
        {
            if (args.GetProperty("session").GetString() != Session)
                return null;
            string[] requested = track == "mix" ? ["system", "mic"] : [track];
            foreach (string key in requested)
            {
                if (!tracks.TryGetValue(key, out var blocks))
                    continue;
                Trim(blocks);
                foreach (var b in blocks)
                {
                    int left = Math.Max(start, b.Start), right = Math.Min(end, b.End);
                    if (left >= right)
                        continue;
                    var data = b.Samples;
                    if (data == null)
                    {
                        data = new short[b.Count];
                        spool!.Position = b.Offset;
                        spool.ReadExactly(System.Runtime.InteropServices.MemoryMarshal.AsBytes(data.AsSpan()));
                    }

                    for (int i = left; i < right; i++)
                    {
                        sum[i - start] += data[i - b.Start];
                        n[i - start]++;
                    }
                }
            }
        }

        using var file = new MemoryStream();
        using var writer = new BinaryWriter(file);
        writer.Write("RIFF"u8);
        writer.Write(36 + sum.Length * 2);
        writer.Write("WAVEfmt "u8);
        writer.Write(16);
        writer.Write((short)1);
        writer.Write((short)1);
        writer.Write(16000);
        writer.Write(32000);
        writer.Write((short)2);
        writer.Write((short)16);
        writer.Write("data"u8);
        writer.Write(sum.Length * 2);
        for (int i = 0; i < sum.Length; i++)
        {
            if (n[i] == 0)
                return null;
            writer.Write((short)(sum[i] / n[i]));
        }

        return file.ToArray();
    }
}
