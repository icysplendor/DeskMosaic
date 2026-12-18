using WinAssistant.Audio.Core;
using WinAssistant.Translation;

// Pass a streaming-asr executable to also verify WAV contents across toggles.
var blocks = new List<(float[][] Tracks, float[] Mix)>();
var mixer = new OutputMixer(3, (tracks, mix) => blocks.Add((tracks, mix)));
mixer.Append(0, Enumerable.Repeat(0.25f, 882).ToArray(), 44100);
mixer.Append(1, Enumerable.Repeat(0.5f, 960).ToArray(), 48000);
mixer.Tick(true);
if (blocks.Count != 1 || blocks[0].Mix.Any(v => v != .75f) ||
    blocks[0].Tracks[2].Any(v => v != 0) || blocks[0].Tracks[0].Any(v => v != .25f))
    throw new Exception("Mismatched rates, channel isolation or inactive endpoint");
mixer.Append(0, [0.9f], 48000);
mixer.Append(1, [0.6f], 48000);
mixer.ChangeRecording(() =>
{
    if (blocks.Count != 2 || blocks[1].Mix[0] != 1f) throw new Exception("Clipping or flush boundary");
});
Console.WriteLine("Mixer checks passed");
if (args.Length == 0) return;

var output = Directory.CreateTempSubdirectory();
try
{
    var recorder = new RecordingSegments(Task.FromResult(args[0]), false, false, output.FullName);
    var files = new List<string>();
    foreach (float sample in new[] { .25f, .5f })
    {
        recorder.Append(Packet(-1), "-speaker");
        recorder.SetEnabled(true);
        recorder.Append(Packet(sample), "-speaker");
        recorder.Append(Packet(-sample), "-headphones");
        recorder.SetEnabled(false);
        recorder.Append(Packet(-1), "-speaker");
    }
    await recorder.FinishAsync(files.Add);
    if (files.Count != 4) throw new Exception("Expected two segments on two outputs");
    foreach (var file in files)
    {
        byte[] wave = File.ReadAllBytes(file);
        if (wave.Length != 82 || BitConverter.ToUInt16(wave, 58) != 1 ||
            BitConverter.ToInt16(wave, 80) != (file.Contains("-speaker-") ? 1 : -1) *
            (files.IndexOf(file) < 2 ? 8191 : 16383))
            throw new Exception("Unexpected audio in recording");
    }
    Console.WriteLine("Recording checks passed");
}
finally { output.Delete(recursive: true); }

static byte[] Packet(float sample)
{
    byte[] packet = new byte[16];
    BitConverter.GetBytes(48000).CopyTo(packet, 4);
    BitConverter.GetBytes(1).CopyTo(packet, 8);
    BitConverter.GetBytes(sample).CopyTo(packet, 12);
    return packet;
}
