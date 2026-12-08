using System.Globalization;
using System.Windows.Markup;

namespace KillSwitch.UI;

/// <summary>Interface language. Texts are written in Russian in the code; English comes from <see cref="Strings.En"/>.
/// Chosen at launch: "ru", "en", or "auto" (Russian for Russian-speaking systems, otherwise English).</summary>
public static class L
{
    public static bool English { get; private set; }

    public static void Apply(string? setting)
    {
        English = setting switch
        {
            "ru" => false,
            "en" => true,
            _ => CultureInfo.CurrentUICulture.TwoLetterISOLanguageName is not ("ru" or "uk" or "be" or "kk" or "ky" or "uz" or "tg" or "hy" or "az" or "ka"),
        };
    }

    public static string T(string russian) =>
        English && Strings.En.TryGetValue(russian, out var english) ? english : russian;
}

/// <summary>XAML: Text="{ui:Tr 'Защита'}".</summary>
[MarkupExtensionReturnType(typeof(string))]
public sealed class TrExtension : MarkupExtension
{
    public string Text { get; set; } = "";
    public TrExtension() { }
    public TrExtension(string text) => Text = text;
    public override object ProvideValue(IServiceProvider serviceProvider) => L.T(Text);
}
