using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace KillSwitch.UI;

/// <summary>A small dialog in the app's glass style (instead of the grey system message box).
/// Returns the index of the pressed button, or -1 when closed with Esc or the window's ×.</summary>
public sealed class Dialog : Window
{
    int result = -1;
    readonly CheckBox? option;
    public bool OptionChecked => option?.IsChecked == true;

    Dialog(string title, string message, string[] buttons, int primary, bool danger, string? optionText)
    {
        Title = "Kill Switch";
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = Brushes.Transparent;
        ResizeMode = ResizeMode.NoResize;
        SizeToContent = SizeToContent.WidthAndHeight;
        ShowInTaskbar = false;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        Topmost = true;

        var panel = new StackPanel { Margin = new Thickness(22, 18, 22, 16), MaxWidth = 420 };
        panel.Children.Add(new TextBlock { Text = title, FontSize = 17, FontWeight = FontWeights.SemiBold, Foreground = Brushes.White, TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(new TextBlock { Text = message, Margin = new Thickness(0, 8, 0, 0), Foreground = new SolidColorBrush(Color.FromArgb(0xB3, 255, 255, 255)), TextWrapping = TextWrapping.Wrap });
        if (optionText != null)
        {
            option = new CheckBox { Content = optionText, Margin = new Thickness(0, 14, 0, 0) };
            panel.Children.Add(option);
        }
        var row = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 18, 0, 0) };
        for (var i = 0; i < buttons.Length; i++)
        {
            var index = i;
            var button = new Button { Content = buttons[i], Padding = new Thickness(14, 5, 14, 5), Margin = new Thickness(8, 0, 0, 0), MinWidth = 90 };
            if (i == primary)
            {
                button.IsDefault = true;
                if (danger) button.Foreground = new SolidColorBrush(Color.FromRgb(0xFF, 0x8A, 0x8A));
                else button.Style = TryFindResource("AccentButtonStyle") as Style ?? button.Style;
            }
            button.Click += (_, _) => { result = index; Close(); };
            row.Children.Add(button);
        }
        panel.Children.Add(row);

        Content = new Border
        {
            CornerRadius = new CornerRadius(14),
            BorderThickness = new Thickness(1),
            BorderBrush = new SolidColorBrush(Color.FromArgb(0x55, 255, 255, 255)),
            Background = new LinearGradientBrush(Color.FromArgb(0xF2, 0x1C, 0x2A, 0x25), Color.FromArgb(0xF2, 0x0D, 0x15, 0x12), 90),
            Child = panel,
            Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 24, ShadowDepth = 4, Opacity = 0.5 },
            Margin = new Thickness(12),
        };
        PreviewKeyDown += (_, e) => { if (e.Key == Key.Escape) { result = -1; Close(); } };
        MouseLeftButtonDown += (_, e) => { if (e.ButtonState == MouseButtonState.Pressed) DragMove(); };
    }

    public static (int Button, bool Option) Show(Window? owner, string title, string message, string[] buttons,
                                                  int primary = 0, bool danger = false, string? option = null)
    {
        var dialog = new Dialog(title, message, buttons, primary, danger, option);
        if (owner is { IsVisible: true }) dialog.Owner = owner; else dialog.WindowStartupLocation = WindowStartupLocation.CenterScreen;
        dialog.ShowDialog();
        return (dialog.result, dialog.OptionChecked);
    }
}
