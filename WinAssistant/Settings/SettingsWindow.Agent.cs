using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Text.Json;

namespace WinAssistant.Settings;
internal sealed partial class SettingsWindow
{
    private UIElement BuildAgentPage(bool dark)
    {
        var config = AgentHost.Config;
        var root = new StackPanel();
        var feedback = new TextBlock
        {
            Foreground = Muted(dark),
            FontSize = 12,
            VerticalAlignment = VerticalAlignment.Center
        };
        var panel = Section(T("本地服务", "Local service"));
        var enabled = Toggle("http://" + AgentHost.Address, config.Enabled);
        enabled.Click += (_, _) =>
        {
            config.Enabled = enabled.IsChecked == true;
            AgentHost.Save();
            AgentHost.Restart();
            Render();
        };
        var badge = new TextBlock
        {
            Text = AgentHost.Running ? T("●  正在运行", "●  Running") : config.Enabled ? T("端口不可用", "Port unavailable") : T("已关闭", "Off"),
            Foreground = AgentHost.Running ? Brush(dark ? "#77D8B2" : "#167855") : Muted(dark),
            VerticalAlignment = VerticalAlignment.Center
        };
        panel.Children.Add(Row(enabled, badge, ActionButton(T("复制接入指令", "Copy instructions"), () =>
        {
            Clipboard.SetText(AgentHost.Instructions);
            feedback.Text = T("已复制", "Copied");
        })));
        var password = new PasswordBox
        {
            Width = 146,
            Height = 28,
            MaxLength = 64,
            VerticalContentAlignment = VerticalAlignment.Center
        };
        panel.Children.Add(Row(Label(config.PasswordHash.Length == 0 ? T("未配对 · 4–64 位字母数字", "Set 4–64 letters or digits") : T("更改密码将撤销连接", "Change to revoke all")), password, ActionButton(T("设置密码", "Set password"), () =>
        {
            if (AgentHost.SetPassword(password.Password))
                Render();
            else
                feedback.Text = T("请输入 4–64 位字母或数字", "Use 4–64 letters or digits");
        }), ActionButton(T("撤销全部", "Revoke all") + $" ({config.Tokens.Count})", () =>
        {
            config.Tokens.Clear();
            AgentHost.Save();
            Render();
        })));
        var client = new ComboBox
        {
            ItemsSource = new[]
            {
                "Codex",
                "Claude Code",
                "OpenClaw"
            },
            SelectedIndex = 0,
            MinWidth = 122
        };
        panel.Children.Add(Row(Label("SKILL.md"), client, ActionButton(T("安装 / 更新", "Install / Update"), () =>
        {
            var dir = new[]
            {
                ".agents",
                ".claude",
                ".openclaw/workspace"
            }[client.SelectedIndex];
            Export(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), dir, "skills", "deskmosaic", "SKILL.md"));
        }), ActionButton(T("导出", "Export"), () =>
        {
            var dialog = new Microsoft.Win32.SaveFileDialog
            {
                FileName = "SKILL.md",
                Filter = "Markdown|*.md"
            };
            if (dialog.ShowDialog(this) == true)
                Export(dialog.FileName);
        }), feedback));
        panel = Section(T("会话与提示", "Session and activity"));
        var minutes = new ComboBox
        {
            ItemsSource = new[]
            {
                1,
                5,
                10,
                30
            },
            SelectedItem = config.Minutes,
            MinWidth = 72
        };
        minutes.SelectionChanged += (_, _) =>
        {
            if (minutes.SelectedItem is int n)
            {
                config.Minutes = n;
                AgentHost.Save();
            }
        };
        var notify = Toggle(T("显示 Agent 活动与修改高亮", "Show activity and highlight edits"), config.Notify);
        notify.Click += (_, _) =>
        {
            config.Notify = notify.IsChecked == true;
            AgentHost.Save();
        };
        panel.Children.Add(Row(Label(T("音频缓存（分钟）", "Audio cache (min)")), minutes, notify));
        var books = Section(T("笔记本权限", "Notebook permissions"));
        books.Children.Add(Label(T("新笔记本默认可读写 · 所有 Agent 共用", "New notebooks allow edits by default · Shared by all agents")));
        books.Loaded += async (_, _) =>
        {
            if (books.Children.Count > 2)
                return;
            try
            {
                var data = await AgentHost.Notebook!.AgentRequest("books", new { });
                foreach (var item in data.GetProperty("books").EnumerateArray())
                {
                    var id = item.GetProperty("id").GetString()!;
                    var access = new ComboBox
                    {
                        ItemsSource = new[]
                        {
                            T("禁止访问", "No access"),
                            T("只读", "Read only"),
                            T("读写", "Read & write")
                        },
                        SelectedIndex = config.Rights.GetValueOrDefault(id, 2),
                        MinWidth = 130,
                        HorizontalAlignment = HorizontalAlignment.Right
                    };
                    access.SelectionChanged += (_, _) =>
                    {
                        config.Rights[id] = access.SelectedIndex;
                        AgentHost.Save();
                    };
                    var row = new DockPanel
                    {
                        Margin = new Thickness(0, 6, 0, 0)
                    };
                    DockPanel.SetDock(access, Dock.Right);
                    row.Children.Add(access);
                    row.Children.Add(Label(item.GetProperty("title").GetString()!));
                    books.Children.Add(row);
                }
            }
            catch
            {
                books.Children.Add(Label(T("笔记本未就绪，请重新打开此页", "Reopen this page when the notebook is ready")));
            }
        };
        return root;
        void Export(string path)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            File.WriteAllText(path, AgentHost.Resource("SKILL.md"));
            feedback.Text = T("已保存", "Saved");
            feedback.ToolTip = path;
        }

        TextBlock Label(string text) => new()
        {
            Text = text,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
            FontSize = 13,
            Foreground = Muted(dark)
        };
        StackPanel Section(string title)
        {
            var content = new StackPanel();
            var card = WaccCard(content, dark, true);
            card.Margin = new Thickness(0, 0, 0, 8);
            root.Children.Add(card);
            content.Children.Add(new TextBlock { Text = title, FontSize = 15, FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 0, 0, 6) });
            return content;
        }

        Button ActionButton(string title, Action click)
        {
            var button = new Button
            {
                Content = title,
                MinHeight = 28,
                Padding = new Thickness(10, 3, 10, 3)
            };
            button.Click += (_, _) =>
            {
                try
                {
                    click();
                }
                catch
                {
                    feedback.Text = T("操作失败", "Action failed");
                }
            };
            return button;
        }

        WrapPanel Row(params FrameworkElement[] items)
        {
            var row = new WrapPanel();
            foreach (var item in items)
            {
                item.Margin = new Thickness(0, 4, 12, 4);
                row.Children.Add(item);
            }

            return row;
        }
    }
}
