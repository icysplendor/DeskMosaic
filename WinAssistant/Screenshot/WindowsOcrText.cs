using System.Text.RegularExpressions;

namespace WinAssistant.Screenshot;

internal static class WindowsOcrText
{
    // Windows OCR can separate individual Han characters as though they were words.
    // Match one separator only, preserving Latin word gaps, tabs and column spacing.
    private const string Chinese = @"[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF〇，。！？；：、（）《》「」『』【】“”‘’…—]";
    private static readonly Regex Separator = new($"(?<={Chinese})[ \u00A0\u3000](?={Chinese})");

    internal static string CleanLine(string text) => Separator.Replace(text.Trim(), "");
}
