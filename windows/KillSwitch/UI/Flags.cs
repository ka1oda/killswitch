using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace KillSwitch.UI;

/// <summary>Country flags (public domain, from hampusborgos/country-flags), bundled as small PNGs:
/// Windows fonts draw flag emoji as two letters.</summary>
public static class Flags
{
    static readonly Dictionary<string, ImageSource?> cache = new();

    public static ImageSource? For(string code)
    {
        code = code.ToUpperInvariant();
        lock (cache)
        {
            if (cache.TryGetValue(code, out var known)) return known;
            ImageSource? image = null;
            if (code.Length == 2 && code.All(c => c is >= 'A' and <= 'Z'))
            {
                try
                {
                    var bitmap = new BitmapImage();
                    bitmap.BeginInit();
                    bitmap.UriSource = new Uri($"pack://application:,,,/Assets/Flags/{code}.png");
                    bitmap.CacheOption = BitmapCacheOption.OnLoad;
                    bitmap.EndInit();
                    bitmap.Freeze();
                    image = bitmap;
                }
                catch { }
            }
            cache[code] = image;
            return image;
        }
    }
}
