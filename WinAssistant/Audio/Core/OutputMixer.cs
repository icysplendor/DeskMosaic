namespace WinAssistant.Audio.Core;

// Drain all endpoints on one 48 kHz clock. Keep a small jitter buffer so an
// idle endpoint contributes silence without delaying the other devices.
internal sealed class OutputMixer(int count, Action<float[][], float[]> emit)
{
    private readonly Queue<float>[] queues = Enumerable.Range(0, count).Select(_ => new Queue<float>()).ToArray();
    private readonly double[] positions = new double[count];
    private long next;

    internal void ChangeRecording(Action change)
    {
        lock (queues)
        {
            // Drain pre-switch samples under the old recording state.
            Tick(true);
            change();
        }
    }

    internal void Append(int index, float[] samples, int rate)
    {
        lock (queues)
        {
            var queue = queues[index];
            double position = positions[index];
            for (; position < samples.Length; position += rate / 48000.0)
            {
                int i = (int)position;
                float a = samples[i], b = samples[Math.Min(i + 1, samples.Length - 1)];
                queue.Enqueue(a + (b - a) * (float)(position - i));
            }
            positions[index] = position - samples.Length;
            if (queue.Count > 48000 * 5) throw new IOException("输出缓冲区已满 / Playback buffer full");
        }
    }

    internal void Tick(bool flush = false)
    {
        lock (queues)
        {
            long now = Environment.TickCount64;
            if (next == 0) next = now + 100;
            if (now - next > 5000) next = now;
            while (flush ? queues.Any(q => q.Count > 0) : now >= next)
            {
                next += 20;
                var tracks = new float[count][];
                var mix = new float[960];
                for (int i = 0; i < count; i++)
                {
                    var track = tracks[i] = new float[960];
                    for (int j = 0; j < track.Length && queues[i].TryDequeue(out float value); j++)
                        mix[j] += track[j] = value;
                }
                for (int j = 0; j < mix.Length; j++) mix[j] = Math.Clamp(mix[j], -1f, 1f);
                emit(tracks, mix);
            }
            if (flush) next = 0;
        }
    }
}
