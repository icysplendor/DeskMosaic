using WinAssistant.Infrastructure;
using WinAssistant.Audio.UI;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Automation;
using System.Windows.Threading;
using System.Windows.Input;
using System.Windows.Controls.Primitives;
using System.Windows.Shell;
using System.Windows.Documents;
using System.Text;
using WinAssistant.Settings;

namespace WinAssistant.Translation;

internal sealed class TranslationWindow : Window
{
    private const int ImportSource = 3;
    private const double ToolbarIconSize = 28;
    private const double SessionActionWidth = 82;
    private const double SessionActionSpacing = 4;
    private static readonly string[] AudioExtensions = [".wav", ".mp3", ".m4a", ".aac", ".flac", ".ogg", ".opus", ".aif", ".aiff", ".webm"];
    private string? audioFile;
    private bool changingSource;
    private bool fileSession;
    private bool fileCompleted;
    private readonly Button fileNotice = new() { Visibility = Visibility.Collapsed, HorizontalAlignment = HorizontalAlignment.Left };
    private readonly ComboBoxItem importAudioOption = new();
    private readonly StackPanel captions = new();
    private readonly ScrollViewer history;
    private readonly DispatcherTimer chromeTimer = new() { Interval = TimeSpan.FromMilliseconds(80) };
    private ContextMenu? exportMenu;
    private long? pointerLeftAt;
    private long revealUntil;
    private readonly TextBlock status = new() { TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
    private readonly Border statusIndicator = new() { Width = 8, Height = 8, CornerRadius = new CornerRadius(4), Margin = new Thickness(0, 0, 7, 0), VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock empty = new() { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private Border? latest;
    private (int Paragraph, int Turn, double RelativeY)? readingAnchor;
    private Brush Accent => (Brush)Resources["CaptionAccent"];
    private Brush Muted => (Brush)Resources["CaptionMuted"];
    private Brush Line => (Brush)Resources["CaptionLine"];
    private Brush Danger => (Brush)Resources["CaptionDanger"];
    private readonly Button start = new();
    private readonly Button twoWay = new();
    private readonly Button endSession = new() { Visibility = Visibility.Collapsed };
    private readonly Button clear = new() { IsEnabled = false };
    private readonly CheckBox transcribeOnly = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly CheckBox recordAudio = new() { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 0, 0) };
    private readonly CheckBox advancedReview = new() { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 0, 0) };
    private readonly Button setupReview = new() { Margin = new Thickness(6, 0, 0, 0) };
    private readonly Button outputs = new() { Margin = new Thickness(4, 0, 0, 0) };
    private HashSet<string>? selectedOutputs;
    private TranslationOptions? live;
    private readonly List<string> changes = [];
    private readonly CheckBox showSource = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly ComboBox audioSource = new() { Width = 112, VerticalAlignment = VerticalAlignment.Center };
    private readonly ComboBox sourceLanguage = new() { Width = 94, SelectedValuePath = "Tag" };
    private readonly ComboBox targetLanguage = new() { Width = 94, SelectedValuePath = "Tag" };
    private readonly Button swapLanguages = new() { Width = ToolbarIconSize };
    private readonly ComboBox compute = new() { Width = 70, SelectedValuePath = "Tag" };
    private readonly ComboBox originalSize = new() { Width = 44 };
    private readonly ComboBox translationSize = new() { Width = 44 };
    private readonly Button export = new() { IsEnabled = false };
    private readonly List<TranslationCaption> transcript = new();
    private sealed record CaptionRow(Border Card, TextBlock Original, TextBlock Translation, TextBox Speaker,
        TextBlock Time, TextBlock Review);

    private readonly Dictionary<int, CaptionRow[]> visibleRows = new();
    private readonly Dictionary<int, string> speakerNames = new();
    private CancellationTokenSource? session;
    private CancellationTokenSource? finishInput;
    private Task? sessionCompletion;
    private bool recordingSession;
    private bool identifiesSpeakers;
    private bool sourceOnlySession;
    private bool listening;
    private bool speechReady;
    private bool twoWaySession;
    private int clearedThroughCaption;

    internal TranslationWindow(Action openSettings)
    {
        Title = T("录写/翻译", "Transcribe / Translate");
        Width = 820;
        Height = 490;
        MinWidth = ConfigurationStore.Shared.Configuration.Audio.Language == "en-US" ? 900 : 780;
        MinHeight = 310;
        FontSize = 13;
        Topmost = true;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        history = new ScrollViewer { Content = captions, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        history.ScrollChanged += (_, args) =>
        {
            if (args.VerticalChange != 0 && args.ExtentHeightChange == 0) readingAnchor = null;
        };
        start.Click += (_, _) => Toggle(twoWayMode: false);
        twoWay.Click += (_, _) => Toggle(twoWayMode: true);
        endSession.Click += (_, _) =>
        {
            if (session is not null) Toggle(twoWayMode: false);
        };
        clear.Click += (_, _) => ConfirmClearTranscript();
        showSource.Click += (_, _) =>
        {
            bool visible = showSource.IsChecked == true;
            ConfigurationStore.Shared.Update(config => config.Translation.ShowSource = visible);
            UpdateOriginals(visible);
        };
        Closing += async (_, args) =>
        {
            if (session is null) return;
            args.Cancel = true;
            await StopAndWaitAsync();
            if (IsVisible) Close();
        };
        Build(openSettings);
    }

    private void Build(Action openSettings)
    {
        var dark = ConfigurationStore.Shared.Configuration.Audio.Theme.Equals("Dark", StringComparison.OrdinalIgnoreCase);
        Background = ColorBrush(dark ? "#20222C" : ThemeManager.IceWhite);
        Resources["CaptionText"] = Foreground = ColorBrush(dark ? "#ECF2FA" : "#172235");
        Resources["CaptionSurface"] = ColorBrush(dark ? "#262832" : ThemeManager.IceWhite);
        Resources["CaptionMuted"] = ColorBrush(dark ? "#AABBD0" : "#52627A");
        Resources["CaptionLine"] = ColorBrush(dark ? "#444754" : "#DADCE3");
        Resources["CaptionHighlight"] = ColorBrush(dark ? "#393E50" : "#E1E5EE");
        Resources["CaptionAccent"] = ColorBrush("#4C5872");
        Resources["CaptionDanger"] = ColorBrush("#B33D4C");
        Resources.MergedDictionaries.Add(new ResourceDictionary
        {
            Source = new Uri("pack://application:,,,/Translation/TranslationWindowStyles.xaml", UriKind.Absolute)
        });
        var root = new DockPanel { Margin = new Thickness(8, 2, 8, 2) };
        var preferencesBar = new DockPanel { Height = 36, Margin = new Thickness(0, 2, 0, 2) };
        TextElement.SetFontSize(preferencesBar, 12);
        var toolbar = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var utility = new StackPanel
        {
            Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center
        };
        DockPanel.SetDock(utility, Dock.Right);
        preferencesBar.Children.Add(utility);
        preferencesBar.Children.Add(toolbar);
        DockPanel.SetDock(preferencesBar, Dock.Top);
        root.Children.Add(preferencesBar);

        foreach (var picker in new[] { audioSource, sourceLanguage, targetLanguage })
            picker.Style = (Style)Resources["CaptionPicker"];
        foreach (var action in new[] { start, twoWay, endSession })
        {
            action.Style = (Style)Resources["CaptionToolbarButton"];
            action.Width = SessionActionWidth;
            action.Padding = new Thickness(2, 0, 2, 0);
            action.FontSize = 13;
        }
        var actionInk = dark ? Brushes.White : ColorBrush(ThemeManager.ButtonInk);
        start.Background = start.BorderBrush = dark ? Accent : ColorBrush(ThemeManager.GrayBlue);
        start.Foreground = twoWay.Foreground = actionInk;
        start.Content = T("开始", "Start");
        twoWay.Background = twoWay.BorderBrush = ColorBrush(dark ? "#5A6987" : "#C3D1EE");
        twoWay.Content = T("互译", "Two-way");

        endSession.Width = 2 * SessionActionWidth + SessionActionSpacing;
        endSession.Background = endSession.BorderBrush = Danger;
        endSession.Foreground = Brushes.White;
        ToolTipService.SetShowOnDisabled(twoWay, true);
        showSource.Foreground = Foreground;
        showSource.Content = T("显示原文", "Show source");
        showSource.ToolTip = T("译文定稿后继续显示原文", "Keep the source visible after the translation is final");
        var settings = new Button();
        StyleToolbarIcon(settings, "\uE713", T("录写/翻译设置", "Transcribe / Translate settings"));
        settings.Click += (_, _) => { Hide(); Stop(); openSettings(); };
        StyleToolbarIcon(export, "\uE74E", T("导出全文", "Export transcript"));
        export.Click += (_, _) => OpenExportMenu();
        audioSource.ToolTip = T("音源", "Audio source");
        AutomationProperties.SetName(audioSource, T("音源", "Audio source"));

        var state = new DockPanel
        {
            MaxWidth = 155, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(8, 0, 0, 0)
        };
        status.Foreground = Muted;
        DockPanel.SetDock(statusIndicator, Dock.Left);
        state.Children.Add(statusIndicator);
        agentActivity.Foreground = Muted;
        agentTimer.Tick += (_, _) => { agentTimer.Stop(); agentActivity.Visibility = Visibility.Collapsed; };
        DockPanel.SetDock(agentActivity, Dock.Left);
        state.Children.Add(agentActivity);
        state.Children.Add(status);

        audioSource.Items.Add(T("电脑声音", "System audio"));
        audioSource.Items.Add(T("麦克风", "Microphone"));
        audioSource.Items.Add(T("电脑声＋麦克风", "System + mic"));
        importAudioOption.Content = T("导入音频", "Import audio");
        audioSource.Items.Add(importAudioOption);
        audioSource.SelectionChanged += (_, _) =>
        {
            int index = audioSource.SelectedIndex;
            outputs.Visibility = index is 0 or 2 ? Visibility.Visible : Visibility.Collapsed;
            if (index < 0 || session is not null || changingSource) return;
            if (index == ImportSource)
            {
                ChooseAudioFile();
                return;
            }
            if (audioFile is not null) SetAudioFile(null, index);
            var options = ConfigurationStore.Shared.Configuration.Translation;
            bool system = index is 0 or 2;
            bool microphone = index is 1 or 2;
            if (options.SystemAudio == system && options.Microphone == microphone) return;
            ConfigurationStore.Shared.Update(config =>
            {
                config.Translation.SystemAudio = system;
                config.Translation.Microphone = microphone;
            });
        };
        sourceLanguage.SelectionChanged += (_, _) =>
        {
            var options = SessionOptions();
            if (options.UseLmtTranslation && sourceLanguage.SelectedValue is string source)
            {
                var available = options.TargetLanguagesFor(source);
                var selected = TranslationOptions.SelectLanguage(targetLanguage.SelectedValue as string, available, "English");
                FillLanguagePicker(targetLanguage, available, selected);
            }
            UpdateLanguageControls();
        };
        targetLanguage.SelectionChanged += (_, _) => UpdateLanguageControls();
        StyleToolbarIcon(swapLanguages, "\uE8AB", T("交换语言", "Swap languages"));
        swapLanguages.Margin = new Thickness(4, 0, 4, 0);
        swapLanguages.Click += (_, _) =>
        {
            var source = sourceLanguage.SelectedValue;
            sourceLanguage.SelectedValue = targetLanguage.SelectedValue;
            targetLanguage.SelectedValue = source;
        };
        AutomationProperties.SetName(sourceLanguage, T("源语言", "Source language"));
        AutomationProperties.SetName(targetLanguage, T("目标语言", "Target language"));
        sourceLanguage.ToolTip = T("源语言", "Source language");
        targetLanguage.ToolTip = T("目标语言", "Target language");
        var sessionBar = new DockPanel { Height = 36, Margin = new Thickness(0, 2, 0, 2) };
        var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        DockPanel.SetDock(actions, Dock.Left);
        sessionBar.Children.Add(actions);
        sessionBar.Children.Add(state);
        DockPanel.SetDock(sessionBar, Dock.Top);
        root.Children.Insert(0, sessionBar);
        actions.Children.Add(audioSource);
        actions.Children.Add(outputs);
        StyleToolbarIcon(fileNotice, "\uE8E5", T("更换音频文件", "Change audio file"));
        fileNotice.Margin = new Thickness(4, 0, 0, 0);
        fileNotice.Click += (_, _) => ChooseAudioFile();
        actions.Children.Add(fileNotice);
        actions.Children.Add(ToolbarDivider());
        toolbar.Children.Add(sourceLanguage);
        toolbar.Children.Add(swapLanguages);
        toolbar.Children.Add(targetLanguage);
        toolbar.Children.Add(ToolbarDivider());
        ToolTipService.SetShowOnDisabled(transcribeOnly, true);
        transcribeOnly.Foreground = Foreground;
        transcribeOnly.Content = T("仅记录", "Transcribe only");
        transcribeOnly.ToolTip = T("仅记录原文字幕", "Record source captions only");
        transcribeOnly.Click += (_, _) =>
        {
            if (live is not null)
            {
                live.TranscribeOnly = transcribeOnly.IsChecked == true;
                sourceOnlySession &= live.TranscribeOnly;
                LogChange(transcribeOnly);
            }
            UpdateLanguageControls();
        };
        actions.Children.Add(transcribeOnly);
        recordAudio.Foreground = Foreground;
        recordAudio.Content = T("录音", "Record");
        ToolTipService.SetShowOnDisabled(recordAudio, true);
        recordAudio.Click += (_, _) =>
        {
            bool enabled = recordAudio.IsChecked == true;
            if (live is not null)
            {
                try { live.ChangeRecording?.Invoke(enabled); }
                catch (Exception error)
                {
                    recordAudio.IsChecked = recordingSession;
                    MessageBox.Show(this, error.Message, Title, MessageBoxButton.OK, MessageBoxImage.Error);
                    return;
                }
                recordingSession = enabled;
                AgentHost.Audio.Recording = enabled;
                LogChange(recordAudio);
            }
            ConfigurationStore.Shared.Update(config => config.Translation.RecordAudio = enabled);
        };
        actions.Children.Add(recordAudio);
        setupReview.Style = outputs.Style = (Style)Resources["CaptionToolbarButton"];
        setupReview.Padding = outputs.Padding = new Thickness(6, 0, 6, 0);
        outputs.Click += (_, _) => ChooseOutputs();
        UpdateOutputs();
        setupReview.Content = T("精细校准 · 去安装", "Refine · Set up");
        ToolTipService.SetShowOnDisabled(setupReview, true);
        setupReview.Click += (_, _) =>
        {
            Hide();
            openSettings();
        };
        actions.Children.Add(setupReview);
        advancedReview.Content = T("精细校准", "Refine");
        ToolTipService.SetShowOnDisabled(advancedReview, true);
        advancedReview.Click += (_, _) =>
        {
            bool enabled = advancedReview.IsChecked == true;
            ConfigurationStore.Shared.Update(config =>
            {
                var options = config.Translation;
                if (options.SelectedMossModel.Length == 0) return;
                options.ReviewModel = enabled ? "moss" : "x-asr";
                if (enabled) options.EnableCorrection = true;
                options.MultiSpeaker = false;
            });
            UpdateAdvancedReview(SessionOptions());
        };
        Activated += (_, _) => UpdateAdvancedReview(SessionOptions());
        actions.Children.Add(advancedReview);
        actions.Children.Add(ToolbarDivider());
        actions.Children.Add(start);
        actions.Children.Add(twoWay);
        actions.Children.Add(endSession);
        twoWay.Margin = new Thickness(SessionActionSpacing, 0, 0, 0);
        foreach (var picker in new[] { compute, originalSize, translationSize })
            picker.Style = (Style)Resources["CaptionPicker"];
        compute.Items.Add(new ComboBoxItem { Tag = "auto", Content = T("自动", "Auto") });
        compute.Items.Add(new ComboBoxItem { Tag = "cpu", Content = "CPU" });
        compute.Items.Add(new ComboBoxItem { Tag = "gpu", Content = "GPU" });
        compute.ToolTip = T("自动优先用 Vulkan GPU 生成译文。无可用 GPU 时使用 CPU。",
            "Automatic prefers Vulkan GPU for translation, with CPU fallback.");
        compute.SelectionChanged += (_, _) =>
        {
            if (compute.SelectedValue is string mode && ConfigurationStore.Shared.Configuration.Translation.Compute != mode)
                ConfigurationStore.Shared.Update(config => config.Translation.Compute = mode);
        };
        originalSize.ItemsSource = translationSize.ItemsSource = TranslationOptions.FontSizes;
        originalSize.SelectionChanged += (_, _) => SaveFontSizes();
        translationSize.SelectionChanged += (_, _) => SaveFontSizes();
        AutomationProperties.SetName(compute, T("推理设备", "Compute"));
        toolbar.Children.Add(compute);
        toolbar.Children.Add(ToolbarDivider());
        AddPreference(T("原文", "Orig."), T("原文字号", "Source size"), originalSize);
        AddPreference(T("译文", "Trans."), T("译文字号", "Translation size"), translationSize);
        toolbar.Children.Add(showSource);
        utility.Children.Add(export);
        StyleToolbarIcon(clear, "\uE74D", T("清空当前字幕", "Clear current captions"));
        clear.Margin = settings.Margin = new Thickness(4, 0, 0, 0);
        utility.Children.Add(clear);
        utility.Children.Add(settings);

        var captionSurface = new Grid();
        captions.Margin = new Thickness(8);
        captionSurface.Children.Add(history);
        empty.Text = T("选择音源和语言，然后开始录写。", "Choose an audio source and languages, then start transcription.");
        empty.Foreground = Muted;
        captionSurface.Children.Add(empty);
        var captionFrame = new Border
        {
            Background = (Brush)Resources["CaptionSurface"], BorderBrush = Line,
            BorderThickness = new Thickness(0, 1, 0, 1), Child = captionSurface
        };
        root.Children.Add(captionFrame);

        void StyleToolbarIcon(Button button, string glyph, string label)
        {
            button.Style = (Style)Resources["CaptionToolbarButton"];
            button.Content = glyph;
            button.FontFamily = new FontFamily("Segoe MDL2 Assets");
            button.Width = ToolbarIconSize;
            button.FontSize = 14;
            button.ToolTip = label;
            AutomationProperties.SetName(button, label);
        }

        void AddPreference(string title, string description, ComboBox picker)
        {
            var field = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 6, 0), ToolTip = description };
            AutomationProperties.SetName(picker, description);
            field.Children.Add(new Label
            {
                Content = title, Target = picker, Foreground = Muted,
                VerticalAlignment = VerticalAlignment.Center, Padding = new Thickness(0, 0, 4, 0)
            });
            field.Children.Add(picker);
            toolbar.Children.Add(field);
        }
        Border ToolbarDivider() => new()
        {
            Width = 1, Height = 16, Background = Line, Margin = new Thickness(5, 0, 5, 0)
        };
        AllowDrop = true;
        PreviewDragOver += (_, args) =>
        {
            args.Effects = session is null && DropFile(args.Data) is not null ? DragDropEffects.Copy : DragDropEffects.None;
            args.Handled = true;
        };
        PreviewDrop += (_, args) =>
        {
            if (session is null && DropFile(args.Data) is { } file) SetAudioFile(file, reselected: true);
            args.Handled = true;
        };
        var shell = DeskWindowChrome.Wrap(this, root, dark);
        var titleBar = shell.Children[0];
        var chrome = WindowChrome.GetWindowChrome(this);
        double titleHeight = chrome.CaptionHeight;
        double expandedMinimumHeight = MinHeight;
        double controlsHeight = 0;
        Content = new Border
        {
            Child = shell, Background = Background, BorderThickness = new Thickness(1),
            BorderBrush = ColorBrush(dark ? "#5C6270" : "#AEB6C3"), CornerRadius = new CornerRadius(8),
            SnapsToDevicePixels = true
        };

        void ShowControls(bool visible)
        {
            var visibility = visible ? Visibility.Visible : Visibility.Collapsed;
            if (titleBar.Visibility == visibility) return;
            if (!visible)
            {
                controlsHeight = titleBar.RenderSize.Height
                    + sessionBar.Height + sessionBar.Margin.Top + sessionBar.Margin.Bottom
                    + preferencesBar.Height + preferencesBar.Margin.Top + preferencesBar.Margin.Bottom;
            }
            double heightChange = visible ? controlsHeight : -controlsHeight;
            var bounds = WindowState == WindowState.Normal
                ? new Rect(Left, Top, ActualWidth, ActualHeight) : RestoreBounds;
            titleBar.Visibility = preferencesBar.Visibility = sessionBar.Visibility = visibility;
            chrome.CaptionHeight = visible ? titleHeight : 0;
            MinHeight = expandedMinimumHeight - (visible ? 0 : controlsHeight);
            Height = bounds.Height + heightChange;
            Top = bounds.Top - heightChange;
        }

        bool PickerIsOpen() => audioSource.IsDropDownOpen || sourceLanguage.IsDropDownOpen
            || targetLanguage.IsDropDownOpen || compute.IsDropDownOpen || originalSize.IsDropDownOpen
            || translationSize.IsDropDownOpen || exportMenu?.IsOpen == true;

        chromeTimer.Tick += (_, _) =>
        {
            if (session is null)
            {
                chromeTimer.Stop();
                pointerLeftAt = null;
                ShowControls(true);
                return;
            }
            if (WindowState == WindowState.Minimized || !IsVisible || !NativeMethods.GetCursorPos(out var cursor))
                return;
            var point = PointFromScreen(new Point(cursor.X, cursor.Y));
            var now = Environment.TickCount64;
            if (WindowState == WindowState.Maximized || new Rect(RenderSize).Contains(point)
                || PickerIsOpen() || Mouse.Captured is not null || now < revealUntil)
            {
                pointerLeftAt = null;
                ShowControls(true);
                return;
            }
            pointerLeftAt ??= now;
            if (now - pointerLeftAt >= 350) ShowControls(false);
        };
        PreviewKeyDown += (_, _) =>
        {
            revealUntil = Environment.TickCount64 + 3000;
            ShowControls(true);
        };
        Closed += (_, _) => {
            chromeTimer.Stop(); agentTimer.Stop(); AgentHost.Translation = null;
            AgentHost.Audio.Stop(); AgentHost.Audio.Clear();
        };
        SetStatus(T("就绪", "Ready"));

    }

    private void SetStatus(string text, bool listening = false, bool failed = false, string? details = null)
    {
        this.listening = listening;
        status.Text = text;
        statusIndicator.Background = failed || (listening && recordingSession) ? ColorBrush("#B33D42")
            : listening ? ColorBrush("#20A765") : Muted;
        status.ToolTip = statusIndicator.ToolTip = string.Join("\n", changes.Prepend(details ?? text));
        AutomationProperties.SetName(statusIndicator, text);
        if (captions.Children.Count == 0)
            empty.Text = speechReady && listening ? T("等待语音…", "Waiting for speech…") : text;
    }

    private static Brush ColorBrush(string hex) => (Brush)new BrushConverter().ConvertFromString(hex)!;

    private string LiveLabel() => recordingSession ? T("正在录音", "Recording")
        : live?.TranscribeOnly == true ? T("正在记录原文", "Transcribing")
        : twoWaySession ? T("正在互译", "Two-way") : T("正在监听", "Listening");

    private void LogChange(CheckBox control)
    {
        changes.Add($"[{DateTime.Now:HH:mm:ss}] {control.Content} · {(control.IsChecked == true ? T("开", "On") : T("关", "Off"))}");
        SetStatus(LiveLabel(), listening: true);
        export.IsEnabled = true;
    }

    private void UpdateOutputs()
    {
        outputs.Content = (selectedOutputs is null ? T("全部输出", "All outputs") : T($"输出 {selectedOutputs.Count}", $"{selectedOutputs.Count} outputs")) + " ▾";
        outputs.ToolTip = T("选择要监听的播放设备，可多选", "Select one or more playback devices");
    }

    private void ChooseOutputs()
    {
        try
        {
            var devices = Audio.Core.TranslationAudioCapture.Outputs();
            var menu = new ContextMenu { PlacementTarget = outputs, Placement = PlacementMode.Bottom };
            var all = new MenuItem { Header = T("全部输出", "All outputs"), IsChecked = selectedOutputs is null };
            all.Click += (_, _) => { selectedOutputs = null; UpdateOutputs(); };
            menu.Items.Add(all);
            foreach (var device in devices)
            {
                var entry = new MenuItem { Header = device.Name, IsCheckable = true,
                    IsChecked = selectedOutputs?.Contains(device.Id) ?? true, StaysOpenOnClick = true };
                entry.Click += (_, _) =>
                {
                    var ids = devices.Where(d => selectedOutputs?.Contains(d.Id) ?? true).Select(d => d.Id).ToHashSet();
                    if (entry.IsChecked) ids.Add(device.Id);
                    else if (ids.Count <= 1) { entry.IsChecked = true; return; }
                    else ids.Remove(device.Id);
                    selectedOutputs = ids.Count == devices.Count ? null : ids;
                    all.IsChecked = selectedOutputs is null;
                    UpdateOutputs();
                };
                menu.Items.Add(entry);
            }
            menu.IsOpen = true;
        }
        catch (Exception error) { SetStatus(error.Message, failed: true); }
    }

    private void UpdateLanguageControls()
    {
        sourceLanguage.IsEnabled = session is null && sourceLanguage.Items.Count != 0;
        bool translating = transcribeOnly.IsChecked != true;
        bool switching = live is not null && listening && !fileSession &&
            session?.IsCancellationRequested == false && finishInput?.IsCancellationRequested != true;
        outputs.IsEnabled = session is null;
        transcribeOnly.IsEnabled = session is null || switching && live!.SelectedTranslationModel.Length != 0;
        transcribeOnly.ToolTip = switching && !transcribeOnly.IsEnabled
            ? T("请先安装文本翻译模型", "Install a translation model first")
            : T("从下一段起只显示原文，不翻译", "Skip translation from the next passage");
        recordAudio.IsEnabled = (session is null || switching) && audioFile is null;
        recordAudio.IsChecked = session is null ? audioFile is null && ConfigurationStore.Shared.Configuration.Translation.RecordAudio : recordingSession;
        recordAudio.ToolTip = audioFile is null
            ? T("随时开关，每次录音单独保存到下载文件夹", "Each recording goes to a separate WAV in Downloads")
            : T("导入音频时无法录音", "Recording is unavailable for imported audio");
        fileNotice.IsEnabled = session is null;
        targetLanguage.IsEnabled = session is null && translating && targetLanguage.Items.Count != 0;
        var options = SessionOptions();
        UpdateAdvancedReview(options);
        bool twoWayReady = options.CanTranslateTwoWay;
        bool running = session is not null;
        bool focusEnd = running && (start.IsKeyboardFocused || twoWay.IsKeyboardFocused);
        bool focusStart = !running && !fileCompleted && endSession.IsKeyboardFocused;

        twoWay.IsEnabled = session is null && !fileCompleted && translating && twoWayReady;
        twoWay.ToolTip = !translating
            ? T("互译需要关闭「仅记录」", "Turn off Transcribe only to use two-way translation")
            : twoWayReady ? T("开始中英互译，按段落自动选择方向", "Start two-way translation and choose a direction per paragraph")
                : T("需要中英流式识别模型和文本翻译模型", "Requires Chinese/English streaming recognition and a translation model");
        start.IsEnabled = !running && !fileCompleted;
        start.Content = fileCompleted ? T("音频执行完毕", "Completed") : T("开始", "Start");
        endSession.Content = twoWaySession ? T("结束互译", "End two-way") : T("结束翻译", "End translation");
        start.Visibility = twoWay.Visibility = running ? Visibility.Collapsed : Visibility.Visible;
        endSession.Visibility = running ? Visibility.Visible : Visibility.Collapsed;
        if (focusEnd) endSession.Focus();
        if (focusStart) start.Focus();
        swapLanguages.IsEnabled = session is null && translating && sourceLanguage.SelectedValue is string source &&
            targetLanguage.SelectedValue is string target &&
            options.SessionSourceLanguages.Contains(target) && options.TargetLanguagesFor(target).Contains(source);
    }

    private void UpdateAdvancedReview(TranslationOptions options)
    {
        bool mossReady = options.SelectedMossModel.Length != 0;

        bool active = mossReady && options.EnableCorrection && options.UsesMossReview;
        advancedReview.Visibility = mossReady ? Visibility.Visible : Visibility.Collapsed;
        setupReview.Visibility = mossReady ? Visibility.Collapsed : Visibility.Visible;
        advancedReview.IsEnabled = setupReview.IsEnabled = session is null && audioFile is null;
        advancedReview.IsChecked = active;
        string help = T("每段说完后，MOSS 会重新听一遍，修正文字和说话人。\n", "MOSS rechecks words and speakers after each passage.\n") +
            (!mossReady ? T("请在设置 → 录写/翻译 → 段末复核下载 MOSS。", "Install MOSS in Settings → Transcribe / Translate → Second pass.")
            : audioFile is not null ? T("仅用于实时录写", "Live audio only")
            : session is not null ? T("请在开始前选择。", "Choose before starting.")
            : active ? T("点击切回普通复核", "Switch to standard review") : T("点击开启精细校准", "Enable refinement"));
        setupReview.ToolTip = advancedReview.ToolTip = help;
        AutomationProperties.SetHelpText(setupReview, help);
        AutomationProperties.SetName(advancedReview, (string)advancedReview.Content);
        AutomationProperties.SetHelpText(advancedReview, help);
        AutomationProperties.SetItemStatus(advancedReview, active ? T("开启", "On") : T("关闭", "Off"));
    }

    internal void Open()
    {
        var options = ConfigurationStore.Shared.Configuration.Translation;
        showSource.IsChecked = options.ShowSource;
        if (!IsVisible && session is null)
        {
            SetAudioFile(null);
            transcribeOnly.IsChecked = false;
            FillLanguagePicker(sourceLanguage, options.AvailableSourceLanguages, options.SelectedSourceLanguage);
            FillLanguagePicker(targetLanguage, options.AvailableTargetLanguages, options.SelectedTargetLanguage);
            UpdateLanguageControls();
        }
        originalSize.SelectedItem = options.SelectedSourceFontSize;
        translationSize.SelectedItem = options.SelectedTargetFontSize;
        if (session is null)
        {
            compute.SelectedValue = options.Compute is "auto" or "cpu" or "gpu" ? options.Compute : "auto";
            var index = (options.SystemAudio, options.Microphone) switch
            {
                (true, true) => 2,
                (true, false) => 0,
                (false, true) => 1,
                _ => -1
            };
            audioSource.SelectedIndex = audioFile is null ? index : ImportSource;
        }
        UpdateLanguageControls();
        UpdateOriginals(showSource.IsChecked == true);
        Show();
        if (WindowState == WindowState.Minimized) WindowState = WindowState.Normal;
        Activate();
    }

    private TranslationOptions SessionOptions()
    {
        var options = ConfigurationStore.Shared.Configuration.Translation.Copy();
        options.ImportedAudio = audioFile is not null;
        return options;
    }

    private void ChooseAudioFile()
    {
        if (session is not null) return;
        var dialog = new Microsoft.Win32.OpenFileDialog
        {
            Title = T("选择音频文件", "Choose an audio file"),
            Filter = T("音频文件", "Audio files") + "|" + string.Join(";", AudioExtensions.Select(ext => "*" + ext))
        };
        if (dialog.ShowDialog(this) == true) SetAudioFile(dialog.FileName, reselected: true);
        else SetAudioFile(audioFile);
    }

    private void SetAudioFile(string? file, int? liveIndex = null, bool reselected = false)
    {
        bool changed = audioFile != file || reselected;
        if (changed) fileCompleted = false;
        audioFile = file;
        var options = SessionOptions();
        changingSource = true;
        try
        {
            importAudioOption.Content = file is null ? T("导入音频", "Import audio") : Path.GetFileName(file);
            audioSource.SelectedIndex = file is not null ? ImportSource : liveIndex ?? ((options.SystemAudio, options.Microphone) switch
            {
                (true, true) => 2, (true, false) => 0, (false, true) => 1, _ => -1
            });
        }
        finally { changingSource = false; }
        fileNotice.Visibility = file is null ? Visibility.Collapsed : Visibility.Visible;
        if (file is not null)
        {
            AutomationProperties.SetName(fileNotice, T("更换音频文件", "Change audio file") + " · " + Path.GetFileName(file));
            fileNotice.ToolTip = file + "\n" + T("点击更换音频文件", "Click to choose another audio file");
        }
        if (!changed) return;
        var source = TranslationOptions.SelectLanguage(sourceLanguage.SelectedValue as string, options.SessionSourceLanguages);
        var target = TranslationOptions.SelectLanguage(targetLanguage.SelectedValue as string, options.TargetLanguagesFor(source), "English");
        FillLanguagePicker(sourceLanguage, options.SessionSourceLanguages, source);
        FillLanguagePicker(targetLanguage, options.TargetLanguagesFor(source), target);
        UpdateLanguageControls();
        SetStatus(file is null ? T("就绪", "Ready") : T("已准备好处理音频", "Ready to process audio"));
    }

    private static string? DropFile(System.Windows.IDataObject data) =>
        data.GetData(DataFormats.FileDrop) is string[] { Length: 1 } files && File.Exists(files[0]) &&
        AudioExtensions.Contains(Path.GetExtension(files[0]), StringComparer.OrdinalIgnoreCase) ? files[0] : null;

    private void FillLanguagePicker(ComboBox picker, string[] available, string selected)
    {
        picker.Items.Clear();
        foreach (string id in available)
        {
            string label = id == "auto" ? T("自动识别", "Auto-detect")
                : T(TranslationOptions.Languages.First(language => language.Id == id).Chinese, id);
            picker.Items.Add(new ComboBoxItem { Tag = id, Content = label });
        }
        picker.SelectedValue = selected;
    }

    internal void Stop()
    {
        if (session is null || session.IsCancellationRequested) return;
        if (recordingSession) SetStatus(T("正在保存录音…", "Saving recording…"));
        session.Cancel();
        UpdateLanguageControls();
    }

    internal async Task StopAndWaitAsync()
    {
        Stop();
        if (sessionCompletion is { } completion) await completion;
    }

    private void Toggle(bool twoWayMode)
    {
        if (session is not null)
        {
            if (finishInput is { IsCancellationRequested: false } input && !session.IsCancellationRequested)
            {
                SetStatus(T("正在处理剩余语音…", "Processing remaining speech…"));
                input.Cancel();
                UpdateLanguageControls();
            }
            else Stop();
            return;
        }
        if (!fileCompleted) sessionCompletion = RunSessionAsync(twoWayMode);
    }

    private async Task RunSessionAsync(bool twoWayMode)
    {
        using var current = new CancellationTokenSource();
        session = current;
        AgentHost.Translation = AgentRead;
        changes.Clear();
        chromeTimer.Start();
        string? file = audioFile;
        fileSession = file is not null;
        bool record = file is null && recordAudio.IsChecked == true;
        recordingSession = record;
        AgentHost.Audio.Begin(record);
        twoWaySession = twoWayMode;
        audioSource.IsEnabled = compute.IsEnabled = false;
        UpdateLanguageControls();
        var options = ConfigurationStore.Shared.Configuration.Translation.Copy();
        using var input = options.EnableCorrection && options.UsesMossReview &&
            options.SelectedMossModel.Length != 0 && file is null ? new CancellationTokenSource() : null;
        finishInput = input;
        options.TranscribeOnly = transcribeOnly.IsChecked == true;
        options.TwoWay = twoWayMode;
        options.OutputIds = selectedOutputs?.ToArray();
        live = file is null ? options : null;
        sourceOnlySession = options.TranscribeOnly;
        identifiesSpeakers = options.SelectedSpeakerModel.Length != 0;
        options.SourceLanguage = sourceLanguage.SelectedValue as string ?? options.SelectedSourceLanguage;
        options.TargetLanguage = targetLanguage.SelectedValue as string ?? options.SelectedTargetLanguage;
        agentTwoWay = twoWayMode;
        agentSources = new {
            imported = fileSession, system = !fileSession && options.SystemAudio, microphone = !fileSession && options.Microphone,
            input_name = !fileSession && options.Microphone ? AgentHost.InputName() : null,
            separate = !fileSession && options.SeparateOutputs && options.SystemAudio, correction = options.EnableCorrection,
            source = options.SourceLanguage, target = options.TargetLanguage, two_way = twoWayMode
        };
        clearedThroughCaption = 0;
        ResetTranscript();
        speakerNames.Clear();
        SetStatus(T("正在加载模型…", "Loading models…"));
        string result = T("已停止", "Stopped");
        bool failed = false;
        bool completed = false;
        string? savedRecording = null;
        Action<string>? onSaved = file is null ? path => savedRecording = savedRecording is null ? path : savedRecording + "\n" + path : null;
        try
        {
            speechReady = false;
            await Task.Run(() => new TranslationEngine().RunAsync(options, () => PostCaption(() =>
            {
                if (!speechReady && input?.IsCancellationRequested != true)
                    SetStatus(record ? T("正在录音 · 加载模型…", "Recording · Loading models…") :
                        T("正在采集 · 加载模型…", "Capturing audio · Loading models…"), listening: true);
                UpdateLanguageControls();
            }), backend => PostCaption(() =>
            {
                if (input?.IsCancellationRequested == true) return;
                speechReady = !fileSession;
                if (fileSession)
                    SetStatus(backend is null ? T("正在识别音频文件…", "Transcribing audio file…")
                        : T("正在处理音频 · 逐段翻译", "Processing audio · Translating") + " · " + backend, listening: true);
                else
                    SetStatus(backend is null ? LiveLabel() : LiveLabel() + " · " + backend, listening: true);
            }), caption => PostCaption(() => ApplyCaption(caption)), current.Token, onSaved, file, input?.Token ?? default));
            completed = fileSession;
        }
        catch (Exception error) when (current.IsCancellationRequested && error is not TranslationRecordingException) { }
        catch (Exception error)
        {
            result = error.Message;
            failed = true;
        }
        finally
        {
            await Dispatcher.InvokeAsync(() => { }, DispatcherPriority.Background);
            if (current.IsCancellationRequested)
                foreach (var item in transcript.Where(item => !item.SourceFinal && (sourceOnlySession || item.SourceOnly)).ToArray())
                    ApplyCaption(item with { SourceFinal = true });
            foreach (var item in transcript.Where(item => item.Review == CaptionReview.Pending ||
                         item.ReviewTurns.Length == 0 && item.Translation is null).ToArray())
                ApplyCaption(item with { Translation = item.Translation ?? "",
                    Review = item.Review == CaptionReview.Pending ? CaptionReview.Unavailable : item.Review });
            fileCompleted = completed && !current.IsCancellationRequested;
            if (fileCompleted) result = T("音频处理完成", "Audio processing complete");
            if (savedRecording is not null && !failed) result = T("录音已保存", "Recording saved");
            SetStatus(result, failed: failed, details: savedRecording);
            live = null;
            session = null;
            finishInput = null;
            recordingSession = false;
            AgentHost.Audio.Stop();
            twoWaySession = false;
            audioSource.IsEnabled = compute.IsEnabled = true;
            UpdateLanguageControls();
        }

        void PostCaption(Action update) => _ = Dispatcher.InvokeAsync(() =>
        {
            if (session == current && !current.IsCancellationRequested) update();
        }, DispatcherPriority.Background);
    }

    private bool agentTwoWay;
    private object? agentSources;
    private readonly Dictionary<int,long> agentVersions = new();
    private long agentVersion;
    private readonly DispatcherTimer agentTimer = new() { Interval = TimeSpan.FromSeconds(2) };
    private object AgentRead(string tool, System.Text.Json.JsonElement args)
    {
        if (AgentHost.Config.Notify) {
            agentTimer.Stop();
            agentActivity.Text = tool == "audio" ? "Agent · WAV" : tool == "status" ? "Agent" : "Agent · CC";
            agentActivity.Visibility = Visibility.Visible;
            agentTimer.Start();
        }
        if (tool != "transcript") return new {
            capture = listening, running = session != null, recording = recordingSession, source_only = transcribeOnly.IsChecked == true,
            sources = agentSources, two_way = agentTwoWay,
            audio = AgentHost.Audio.Status()
        };
        string prefix = AgentHost.Audio.Session + ":";
        string token = args.TryGetProperty("cursor",out var c) ? c.GetString() ?? "" : "";
        long since = 0;
        bool reset = !token.StartsWith(prefix,StringComparison.Ordinal) || !long.TryParse(token[prefix.Length..], out since) || since > agentVersion || since < 0;
        long start = args.TryGetProperty("start_ms",out var a) ? a.GetInt64() : 0;
        long end = args.TryGetProperty("end_ms",out var b) ? b.GetInt64() : long.MaxValue;
        var rows = transcript.Where(p => (reset || agentVersions.GetValueOrDefault(p.Id)>since) && p.EndMs>=start && p.StartMs<end)
            .Select(p => new {id=p.Id,turns=DisplayedRows(p).Select(t=>new {
                original=t.Source,translation=t.Translation,source_final=t.SourceFinal,translation_final=t.TranslationFinal,
                speaker=t.SpeakerId,start_ms=t.StartMs,end_ms=t.EndMs,track=fileSession?"file":t.Microphone?"mic":"system",review=t.Review.ToString()
            })});
        return new {reset,cursor=prefix+agentVersion,rows,withdrawn=Array.Empty<int>()};
    }
    private readonly TextBlock agentActivity = new() {Visibility=Visibility.Collapsed, FontSize=11, Margin=new Thickness(0,0,5,0)};
    private void ApplyCaption(TranslationCaption item)
    {
        int index = item.Id - clearedThroughCaption - 1;
        if (index < 0 || index > transcript.Count) return;
        bool follow = history.ScrollableHeight - history.VerticalOffset <= 2;
        if (follow) readingAnchor = null;
        else CaptureReadingAnchor();
        agentVersions[item.Id] = ++agentVersion;
        bool isNew = index == transcript.Count;
        if (isNew) transcript.Add(item);
        else transcript[index] = item;

        visibleRows.TryGetValue(item.Id, out var rows);
        if (isNew || rows is not null)
        {
            var items = DisplayedRows(item);
            if (rows is null || rows.Length != items.Length ||
                items[0].SpeakerWithinParagraph && !rows[0].Speaker.IsReadOnly)
            {
                int position = rows is null ? captions.Children.Count : captions.Children.IndexOf(rows[0].Card);
                if (rows is not null) captions.Children.RemoveRange(position, rows.Length);
                rows = items.Select(CreateCaptionRow).ToArray();
                visibleRows[item.Id] = rows;
                for (int turn = 0; turn < rows.Length; turn++)
                {
                    rows[turn].Card.Tag = (item.Id, turn);
                    captions.Children.Insert(position++, rows[turn].Card);
                }
            }
            for (int turn = 0; turn < items.Length; turn++) UpdateCaptionRow(rows[turn], items[turn]);

            while (follow && visibleRows.Count > 250 && captions.Children[0] is Border first &&
                   first.Tag is ValueTuple<int, int> entry && visibleRows.Remove(entry.Item1, out var expired))
                captions.Children.RemoveRange(0, expired.Length);

            var last = visibleRows[transcript[^1].Id][^1].Card;
            if (latest != last)
            {
                if (latest is not null)
                {
                    latest.Background = Brushes.Transparent;
                    latest.BorderBrush = Line;
                    latest.BorderThickness = new Thickness(0, 0, 0, 1);
                }
                latest = last;
                latest.Background = (Brush)Resources["CaptionHighlight"];
                latest.BorderBrush = Accent;
                latest.BorderThickness = new Thickness(3, 0, 0, 0);
            }
            empty.Visibility = Visibility.Collapsed;
            clear.IsEnabled = true;
        }
        export.IsEnabled |= item.SourceFinal;
        if (follow) history.ScrollToEnd();
    }

    private void CaptureReadingAnchor()
    {
        if (readingAnchor is not null || history.ViewportHeight <= 0) return;
        double offset = history.VerticalOffset;
        foreach (Border card in captions.Children)
        {
            double top = card.TranslatePoint(new Point(), captions).Y;
            if (top + card.ActualHeight <= offset || card.Tag is not ValueTuple<int, int> entry) continue;
            readingAnchor = (entry.Item1, entry.Item2, top - offset);
            _ = Dispatcher.InvokeAsync(RestoreReadingAnchor, DispatcherPriority.Loaded);
            break;
        }
    }

    private void RestoreReadingAnchor()
    {
        var anchor = readingAnchor;
        readingAnchor = null;
        if (anchor is not { } saved || !visibleRows.TryGetValue(saved.Paragraph, out var rows)) return;
        var card = rows[Math.Min(saved.Turn, rows.Length - 1)].Card;
        double offset = card.TranslatePoint(new Point(), captions).Y - saved.RelativeY;
        if (Math.Abs(offset - history.VerticalOffset) > 0.5) history.ScrollToVerticalOffset(offset);
    }

    private static TranslationCaption[] DisplayedRows(TranslationCaption item) =>
        item.ReviewTurns.Length == 0 ? [item] : item.ReviewTurns;

    private CaptionRow CreateCaptionRow(TranslationCaption item)
    {
        var options = ConfigurationStore.Shared.Configuration.Translation;
        var original = new TextBlock
        {
            Text = item.Source, TextWrapping = TextWrapping.Wrap,
            FontSize = options.SelectedSourceFontSize, Foreground = Muted, Margin = new Thickness(0, 0, 0, 3)
        };
        var translation = new TextBlock
        {
            FontSize = options.SelectedTargetFontSize, FontWeight = FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap
        };
        var origin = new TextBlock
        {
            Text = SourceLabel(item),
            FontSize = 11, Foreground = Muted, VerticalAlignment = VerticalAlignment.Center
        };
        var editing = new TextBlock
        {
            Text = T("编辑中", "Editing"), FontSize = 11, Foreground = Accent, VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(5, 0, 0, 0), Visibility = Visibility.Collapsed
        };
        var speaker = CreateSpeakerLabel(editing);
        var time = new TextBlock
        {
            FontSize = 11, Foreground = Muted, VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(9, 0, 0, 0), ToolTip = T("这段音频的起止时间", "Start and end time of this passage")
        };
        Typography.SetNumeralAlignment(time, FontNumeralAlignment.Tabular);
        var review = new TextBlock
        {
            FontSize = 11, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(9, 0, 0, 0)
        };
        var attribution = new WrapPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 4, 0, 0) };
        attribution.Children.Add(origin);
        attribution.Children.Add(speaker);
        attribution.Children.Add(editing);
        var reviewedTime = new StackPanel { Orientation = Orientation.Horizontal };
        reviewedTime.Children.Add(time);
        reviewedTime.Children.Add(review);
        attribution.Children.Add(reviewedTime);
        var card = new StackPanel();
        card.Children.Add(original);
        card.Children.Add(translation);
        card.Children.Add(attribution);
        var border = new Border
        {
            Child = card, Padding = new Thickness(13, 10, 13, 10),
            Background = Brushes.Transparent, BorderBrush = Line,
            BorderThickness = new Thickness(0, 0, 0, 1), CornerRadius = new CornerRadius(6)
        };
        return new CaptionRow(border, original, translation, speaker, time, review);
    }

    private void UpdateCaptionRow(CaptionRow row, TranslationCaption item)
    {
        if (item.SpeakerWithinParagraph)
        {
            row.Speaker.Tag = 0;
            row.Speaker.Visibility = Visibility.Visible;
            row.Speaker.Text = ScopedSpeakerName(item.SpeakerId);
            row.Speaker.Cursor = Cursors.Arrow;
            row.Speaker.ToolTip = T("说话人编号仅在本段复核内有效", "Speaker numbers apply within this reviewed passage");
        }
        else if (row.Speaker.IsReadOnly)
        {
            bool show = item.SourceFinal && item.Review != CaptionReview.Pending;
            row.Speaker.Tag = show ? item.SpeakerId : 0;
            bool unknown = identifiesSpeakers && show && item.SpeakerId == 0 && item.TurnSources.Length == 0;
            row.Speaker.Visibility = show && (item.SpeakerId > 0 || unknown) ? Visibility.Visible : Visibility.Collapsed;
            row.Speaker.Text = unknown ? T("说话人待确认", "Speaker unconfirmed") : SpeakerName(item.SpeakerId);
            row.Speaker.Cursor = unknown ? Cursors.Arrow : Cursors.Hand;
            row.Speaker.ToolTip = unknown
                ? T("这句话的声音不足以可靠区分说话人", "This phrase cannot be assigned to a speaker reliably")
                : T("双击修改说话人姓名", "Double-click to rename the speaker");
        }
        row.Time.Text = item.TimeRange;
        row.Review.Visibility = item.Review == CaptionReview.None ? Visibility.Collapsed : Visibility.Visible;
        row.Review.Foreground = item.Review is CaptionReview.Revised or CaptionReview.MossReviewed ? Accent : Muted;
        row.Review.Text = item.Review switch
        {
            CaptionReview.Pending => T("复核中", "Reviewing"),
            CaptionReview.Kept => T("已复核 · 保留原文", "Reviewed · Original kept"),
            CaptionReview.Revised => T("已修正", "Revised"),
            CaptionReview.MossReviewed => T("已复核", "Reviewed"),
            CaptionReview.Disabled => T("未复核 · 功能已关闭", "Not reviewed · Disabled"),
            CaptionReview.ModelMissing => T("未复核 · 缺少所选复核模型", "Not reviewed · Selected review model missing"),
            CaptionReview.LanguageUnsupported => T("未复核 · 源语言不支持", "Not reviewed · Unsupported source language"),
            CaptionReview.ModelPreparing => T("未复核 · 模型正在准备", "Not reviewed · Model preparing"),
            CaptionReview.ModelFailed => T("未复核 · 模型加载失败", "Not reviewed · Model failed to load"),
            CaptionReview.NoReviewableText => T("未复核 · 无可复核文字", "Not reviewed · No reviewable text"),
            CaptionReview.AudioUnaligned => T("未复核 · 音频边界不明确", "Not reviewed · Unclear audio boundaries"),
            CaptionReview.OutsideLimits => T("未复核 · 段落长度超出范围", "Not reviewed · Passage length out of range"),
            CaptionReview.QueueFull => T("未复核 · 队列已满", "Not reviewed · Queue full"),
            CaptionReview.Unavailable => T("未复核 · 状态不可用", "Not reviewed · Status unavailable"),
            _ => ""
        };
        row.Original.Text = item.Source;
        row.Original.Foreground = string.IsNullOrEmpty(item.Translation) ? Foreground : Muted;
        row.Translation.Visibility = sourceOnlySession || item.SourceOnly ? Visibility.Collapsed : Visibility.Visible;
        row.Translation.ToolTip = item.SourceFinal && item.TranslationFinal ? null : T("字幕更新中", "Caption may change");
        row.Translation.Text = item.Translation switch
        {
            null => T("正在翻译…", "Translating…"),
            "" => T("未生成译文", "Translation unavailable"),
            _ => item.Translation
        };
        row.Translation.Foreground = string.IsNullOrEmpty(item.Translation) ? Muted : Foreground;
        row.Original.Visibility = ShowOriginal(item, showSource.IsChecked == true)
            ? Visibility.Visible : Visibility.Collapsed;
    }

    private void ResetTranscript()
    {
        captions.Children.Clear();
        transcript.Clear();
        agentVersions.Clear();
        AgentHost.Audio.Clear();
        changes.Clear();
        visibleRows.Clear();
        clear.IsEnabled = export.IsEnabled = false;
        latest = null;
        readingAnchor = null;
        empty.Text = speechReady && listening ? T("等待语音…", "Waiting for speech…") : status.Text;
        empty.Visibility = Visibility.Visible;
        history.ScrollToHome();
    }

    private void ConfirmClearTranscript()
    {
        if (transcript.Count == 0) return;
        string title = T("清空当前字幕？", "Clear current captions?");
        var dialog = new Window
        {
            Owner = this, Title = title, WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Width = 420, SizeToContent = SizeToContent.Height, ResizeMode = ResizeMode.NoResize,
            WindowStyle = WindowStyle.None, AllowsTransparency = true, Background = Brushes.Transparent,
            ShowInTaskbar = false, Foreground = Foreground, FontSize = FontSize
        };
        dialog.Resources["CaptionAccent"] = Accent;
        var panel = new StackPanel();
        var header = new DockPanel();
        var icon = new Border
        {
            Width = 40, Height = 40, CornerRadius = new CornerRadius(10), VerticalAlignment = VerticalAlignment.Top,
            Background = ColorBrush("#22B33D4C"), Margin = new Thickness(0, 0, 14, 0),
            Child = new TextBlock
            {
                Text = "\uE74D", FontFamily = new FontFamily("Segoe MDL2 Assets"), FontSize = 17,
                Foreground = Danger, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center
            }
        };
        DockPanel.SetDock(icon, Dock.Left);
        header.Children.Add(icon);
        var message = new StackPanel();
        message.Children.Add(new TextBlock { Text = title, FontSize = 16, FontWeight = FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap });
        message.Children.Add(new TextBlock
        {
            Text = T("已显示的原文和译文将从窗口和后续导出中移除。录音和已保存的文件会保留。",
                "Visible captions and translations will be removed from the window and future exports. Audio recordings and saved files are kept."),
            TextWrapping = TextWrapping.Wrap, Foreground = Muted, Margin = new Thickness(0, 6, 0, 0)
        });
        header.Children.Add(message);
        panel.Children.Add(header);
        var buttons = new StackPanel
        {
            Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 18, 0, 0)
        };
        var cancel = new Button
        {
            Content = T("保留字幕", "Keep captions"), IsCancel = true, IsDefault = true, Foreground = Foreground,
            Background = (Brush)Resources["CaptionSurface"], BorderBrush = Line, Style = (Style)Resources["CaptionButton"]
        };
        var confirm = new Button
        {
            Content = T("清空字幕", "Clear captions"), Margin = new Thickness(8, 0, 0, 0), Foreground = Brushes.White,
            Background = Danger, BorderBrush = Danger, Style = (Style)Resources["CaptionButton"]
        };
        confirm.Click += (_, _) => dialog.DialogResult = true;
        buttons.Children.Add(cancel);
        buttons.Children.Add(confirm);
        panel.Children.Add(buttons);
        dialog.Content = new Border
        {
            Background = (Brush)Resources["CaptionSurface"], BorderBrush = Line, BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(12), Padding = new Thickness(20), Child = panel
        };
        dialog.Loaded += (_, _) => cancel.Focus();
        if (dialog.ShowDialog() != true || transcript.Count == 0) return;
        clearedThroughCaption = transcript[^1].Id;
        ResetTranscript();
    }

    private string SpeakerName(int id) =>
        speakerNames.GetValueOrDefault(id) ?? $"{T("说话人", "Speaker")} {id}";

    private TextBox CreateSpeakerLabel(TextBlock editing)
    {
        var label = new TextBox
        {
            IsReadOnly = true, Focusable = false, BorderThickness = new Thickness(0), Background = Brushes.Transparent,
            Padding = new Thickness(1, 0, 1, 0), Margin = new Thickness(8, 0, 0, 0),
            Foreground = Foreground, FontSize = 11, MaxWidth = 160, Visibility = Visibility.Collapsed,
            Cursor = Cursors.Hand, ToolTip = T("双击修改说话人姓名", "Double-click to rename the speaker")
        };
        string previousName = "";
        label.VerticalContentAlignment = VerticalAlignment.Center;
        label.PreviewMouseLeftButtonDown += (_, args) =>
        {
            if (args.ClickCount != 2 || !label.IsReadOnly || label.Tag is not int id || id <= 0) return;
            previousName = SpeakerName(id);
            label.IsReadOnly = false;
            label.Focusable = true;
            label.Background = (Brush)Resources["CaptionSurface"];
            label.BorderBrush = Accent;
            label.BorderThickness = new Thickness(1);
            label.Width = 148;
            label.Padding = new Thickness(5, 1, 5, 1);
            label.Cursor = Cursors.IBeam;
            editing.Visibility = Visibility.Visible;
            label.ToolTip = T("正在编辑 · 回车保存，Esc 取消", "Editing · Enter to save, Esc to cancel");
            label.Focus();
            label.SelectAll();
            args.Handled = true;
        };
        label.TextChanged += (_, _) =>
        {
            if (label.IsReadOnly || label.Tag is not int id) return;
            string name = label.Text.Trim();
            if (name.Length == 0) speakerNames.Remove(id);
            else speakerNames[id] = name;
            foreach (var row in visibleRows.Values.SelectMany(rows => rows))
            {
                if (row.Speaker != label && row.Speaker.Tag is int other && other == id && row.Speaker.IsReadOnly)
                    row.Speaker.Text = SpeakerName(id);
            }
        };
        label.PreviewKeyDown += (_, args) =>
        {
            if (label.IsReadOnly || args.Key is not (Key.Enter or Key.Escape)) return;
            if (args.Key == Key.Escape) label.Text = previousName;
            EndEdit();
            Keyboard.ClearFocus();
            args.Handled = true;
        };
        label.LostKeyboardFocus += (_, _) => EndEdit();
        return label;

        void EndEdit()
        {
            if (label.IsReadOnly || label.Tag is not int id) return;
            label.IsReadOnly = true;
            label.Focusable = false;
            label.Background = Brushes.Transparent;
            label.BorderThickness = new Thickness(0);
            label.Width = double.NaN;
            label.Padding = new Thickness(1, 0, 1, 0);
            label.Cursor = Cursors.Hand;
            editing.Visibility = Visibility.Collapsed;
            label.ToolTip = T("双击修改说话人姓名", "Double-click to rename the speaker");
            label.Text = SpeakerName(id);
        }
    }

    private void SaveFontSizes()
    {
        if (originalSize.SelectedItem is not int original || translationSize.SelectedItem is not int translation) return;
        var options = ConfigurationStore.Shared.Configuration.Translation;
        if (options.SourceFontSize != original || options.TargetFontSize != translation)
        {
            ConfigurationStore.Shared.Update(config =>
            {
                config.Translation.SourceFontSize = original;
                config.Translation.TargetFontSize = translation;
            });
        }
        foreach (var row in visibleRows.Values.SelectMany(rows => rows))
        {
            row.Original.FontSize = original;
            row.Translation.FontSize = translation;
        }
    }

    private void UpdateOriginals(bool visible)
    {
        foreach (var (id, rows) in visibleRows)
        {
            var items = DisplayedRows(transcript[id - clearedThroughCaption - 1]);
            for (int index = 0; index < rows.Length; index++)
                rows[index].Original.Visibility = ShowOriginal(items[index], visible) ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    private string ScopedSpeakerName(int speaker) => speaker > 0
        ? T($"本段说话人 {speaker}", $"Passage speaker {speaker}") : T("说话人待确认", "Speaker unconfirmed");

    private string SourceLabel(TranslationCaption item) => fileSession ? T("导入音频", "Imported audio")
        : item.Microphone ? T("麦克风", "Microphone") : T("电脑声音", "System audio");

    private bool ShowOriginal(TranslationCaption item, bool keepSource) =>
        sourceOnlySession || item.SourceOnly ||
        !item.TranslationFinal || (keepSource || string.IsNullOrEmpty(item.Translation)) && item.Translation != item.Source;

    private void OpenExportMenu()
    {
        var menu = new ContextMenu { PlacementTarget = export, Placement = PlacementMode.Bottom };
        if (!sourceOnlySession) AddOption(T("原文和译文", "Source and translation"), true, true);
        AddOption(T("仅原文", "Source only"), true, false);
        if (!sourceOnlySession) AddOption(T("仅译文", "Translation only"), false, true);
        if (changes.Count > 0)
        {
            menu.Items.Add(new Separator());
            var log = new MenuItem { Header = T("切换记录", "Mode history") };
            foreach (string change in changes) log.Items.Add(new MenuItem { Header = change, IsEnabled = false });
            menu.Items.Add(log);
        }
        exportMenu = menu;
        menu.Closed += (_, _) => exportMenu = null;
        menu.IsOpen = true;

        void AddOption(string label, bool includeSource, bool includeTranslation)
        {
            var option = new MenuItem
            {
                Header = label,
                IsEnabled = includeSource || transcript.Any(item => item.SourceFinal && item.TranslationFinal && !string.IsNullOrEmpty(item.Translation))
            };
            option.Click += (_, _) => Export(includeSource, includeTranslation);
            menu.Items.Add(option);
        }
    }

    private void Export(bool includeSource, bool includeTranslation)
    {
        var sections = new List<string>(changes);
        var finalCaptions = transcript.Where(item => item.SourceFinal).SelectMany(item => item.ReviewTurns.Length == 0
            ? new[] { (Caption: item, Paragraph: item.Id) }
            : item.ReviewTurns.Select(turn => (Caption: turn, Paragraph: item.Id)));
        foreach (var (item, paragraph) in finalCaptions)
        {
            string source = includeSource ? item.Source : "";
            string translation = includeTranslation && item.TranslationFinal ? item.Translation ?? "" : "";
            if (source.Length == 0 && translation.Length == 0) continue;

            string heading = SourceLabel(item);
            if (item.SpeakerWithinParagraph)
                heading += " · " + T($"段落 {paragraph}", $"Passage {paragraph}") + " · " + ScopedSpeakerName(item.SpeakerId);
            else if (item.Review != CaptionReview.Pending && item.SpeakerId > 0)
            {
                string speakerId = $"{T("说话人", "Speaker")} {item.SpeakerId}";
                string speaker = speakerNames.TryGetValue(item.SpeakerId, out var name)
                    ? $"{name.ReplaceLineEndings(" ")} ({speakerId})" : speakerId;
                heading += " · " + speaker;
            }
            else if (identifiesSpeakers && item.Review != CaptionReview.Pending && item.TurnSources.Length == 0)
            {
                heading += " · " + T("说话人待确认", "Speaker unconfirmed");
            }
            heading += " · " + item.TimeRange;

            var section = new StringBuilder($"**{MarkdownText(heading)}**");
            if (source.Length > 0)
            {
                if (includeTranslation) section.Append($"\n\n**{T("原文", "Source")}**");
                section.Append($"\n\n{MarkdownText(source)}");
            }
            if (translation.Length > 0)
            {
                if (includeSource) section.Append($"\n\n**{T("译文", "Translation")}**");
                section.Append($"\n\n{MarkdownText(translation)}");
            }
            sections.Add(section.ToString());
        }
        if (sections.Count == 0) return;
        string text = $"# {T("录写/翻译", "Transcribe / Translate")}\n\n{string.Join("\n\n", sections)}\n";

        var picker = new Microsoft.Win32.SaveFileDialog
        {
            Filter = T("Markdown 文档 (*.md)|*.md", "Markdown document (*.md)|*.md"),
            DefaultExt = ".md",
            FileName = $"transcript-{DateTime.Now:yyyyMMdd-HHmmss}.md"
        };
        if (picker.ShowDialog(this) != true) return;
        var temporary = $"{picker.FileName}.{Guid.NewGuid():N}.part";
        try
        {
            try
            {
                File.WriteAllText(temporary, text);
                File.Move(temporary, picker.FileName, overwrite: true);
            }
            finally { File.Delete(temporary); }
        }
        catch (Exception error)
        {
            MessageBox.Show(this, error.Message, T("导出失败", "Export failed"), MessageBoxButton.OK, MessageBoxImage.Error);
        }
    }

    private static string MarkdownText(string value)
    {
        var escaped = new StringBuilder(value.Length);
        foreach (char character in value)
        {
            if ("\\`*_{}[]<>#|".Contains(character)) escaped.Append('\\');
            escaped.Append(character);
        }
        return escaped.ToString();
    }

    private static string T(string chinese, string english) =>
        ConfigurationStore.Shared.Configuration.Audio.Language == "en-US" ? english : chinese;
}
