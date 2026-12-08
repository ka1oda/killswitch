using System.Globalization;
using System.Windows;
using System.Windows.Media;
using System.Windows.Threading;

namespace KillSwitch.UI;

/// <summary>
/// The macOS power switch: a 3D power symbol drawn with characters ("@#%=" lit, ":+x*" in shade),
/// slowly turning. 64 frames per turn — off 8 s, on 5 s, checking 2.5 s. Each frame is built once
/// per colour and cached as a frozen drawing; it only animates while visible.
/// </summary>
public sealed class AsciiPower : FrameworkElement
{
    const double Canvas = 480, CellWidth = 11, CellHeight = 15, FontSize = 15;
    record struct Cell(int Row, int Column, char Glyph, byte Alpha);
    static readonly List<Cell>[] Frames = BuildFrames();

    readonly DispatcherTimer timer = new(DispatcherPriority.Render);
    readonly Dictionary<int, Drawing> cache = new();
    int frame;
    Color color = Color.FromRgb(0xFF, 0x6E, 0x6E);
    double turnSeconds = 8;
    public bool Pressed { get; set; }

    public AsciiPower()
    {
        timer.Tick += (_, _) => { frame = (frame + 1) % Frames.Length; InvalidateVisual(); };
        IsVisibleChanged += (_, _) => UpdateTimer();
        Loaded += (_, _) => UpdateTimer();
        Unloaded += (_, _) => timer.Stop();
    }

    public void Show(Color newColor, double turn)
    {
        if (newColor == color && Math.Abs(turn - turnSeconds) < 0.01) return;
        color = newColor;
        turnSeconds = turn;
        cache.Clear();
        UpdateTimer();
        InvalidateVisual();
    }

    void UpdateTimer()
    {
        timer.Stop();
        if (!IsVisible || !SystemParameters.ClientAreaAnimation) return;
        timer.Interval = TimeSpan.FromSeconds(turnSeconds / Frames.Length);
        timer.Start();
    }

    protected override void OnRender(DrawingContext dc)
    {
        var side = Math.Min(ActualWidth, ActualHeight);
        if (side <= 0) return;
        dc.DrawRectangle(Brushes.Transparent, null, new Rect(0, 0, ActualWidth, ActualHeight)); // hit testing
        if (!cache.TryGetValue(frame, out var drawing)) cache[frame] = drawing = Build(frame);
        var scale = side / Canvas;
        dc.PushTransform(new TranslateTransform((ActualWidth - side) / 2, (ActualHeight - side) / 2));
        dc.PushTransform(new ScaleTransform(scale, scale));
        if (Pressed) dc.PushOpacity(0.7);
        dc.DrawDrawing(drawing);
        if (Pressed) dc.Pop();
        dc.Pop();
        dc.Pop();
    }

    Drawing Build(int index)
    {
        var dpi = VisualTreeHelper.GetDpi(this).PixelsPerDip;
        var face = new Typeface(new FontFamily("Consolas"), FontStyles.Normal, FontWeights.Bold, FontStretches.Normal);
        var glyphs = new Dictionary<(char, byte), FormattedText>();
        var group = new DrawingGroup();
        using (var dc = group.Open())
        {
            foreach (var cell in Frames[index])
            {
                if (!glyphs.TryGetValue((cell.Glyph, cell.Alpha), out var text))
                {
                    var brush = new SolidColorBrush(Color.FromArgb(cell.Alpha, color.R, color.G, color.B));
                    brush.Freeze();
                    text = new FormattedText(cell.Glyph.ToString(), CultureInfo.InvariantCulture, FlowDirection.LeftToRight,
                                             face, FontSize, brush, dpi);
                    glyphs[(cell.Glyph, cell.Alpha)] = text;
                }
                var x = cell.Column * CellWidth - text.Width / 2;
                var y = cell.Row * CellHeight - text.Height / 2;
                dc.DrawText(text, new Point(x, y));
            }
        }
        group.Freeze();
        return group;
    }

    /// <summary>Same model and lighting as the macOS app (SwitchFace.swift).</summary>
    static List<Cell>[] BuildFrames()
    {
        var points = new List<(double x, double y, double z, double nx, double ny, double nz)>();
        void Sample(double x, double y, double z, double nx, double ny, double nz) => points.Add((x, y, z, nx, ny, nz));
        const double rad = Math.PI / 180;
        for (var i = 0; i <= 320; i++)
        {
            var a = (36 + 288 * i / 320.0) * rad;
            for (var r = 64.0; r < 84; r += 2)
            {
                foreach (var side in new[] { -1.0, 1.0 }) Sample(r * Math.Sin(a), r * Math.Cos(a), side * 24, 0, 0, side);
                if (i == 0 || i == 320)
                {
                    var sign = i == 0 ? -1.0 : 1.0;
                    for (var z = -24.0; z <= 24; z += 2) Sample(r * Math.Sin(a), r * Math.Cos(a), z, sign * Math.Cos(a), -sign * Math.Sin(a), 0);
                }
            }
            for (var z = -24.0; z <= 24; z += 2)
                foreach (var (r, sign) in new[] { (64.0, -1.0), (83.0, 1.0) })
                    Sample(r * Math.Sin(a), r * Math.Cos(a), z, sign * Math.Sin(a), sign * Math.Cos(a), 0);
        }
        for (var x = -11.0; x <= 11; x += 2)
            for (var y = 12.0; y < 94; y += 2)
            {
                foreach (var side in new[] { -1.0, 1.0 }) Sample(x, y, side * 24, 0, 0, side);
                for (var z = -24.0; z <= 24; z += 2)
                {
                    if (Math.Abs(x) == 11) Sample(x, y, z, x / 11, 0, 0);
                    if (y == 12 || y == 92) Sample(x, y, z, 0, y == 92 ? 1 : -1, 0);
                }
            }
        var bright = "@#%=".ToCharArray();
        var dim = ":+x*".ToCharArray();
        var frames = new List<Cell>[64];
        for (var f = 0; f < 64; f++)
        {
            var yaw = -23 * rad + 2 * Math.PI * f / 64;
            double co = Math.Cos(yaw), si = Math.Sin(yaw);
            var cells = new Dictionary<int, (double depth, double light)>();
            foreach (var p in points)
            {
                var tx = p.x * co + p.z * si;
                var depth = p.z * co - p.x * si;
                var column = (int)Math.Round((240 + tx * 2.38) / CellWidth, MidpointRounding.AwayFromZero);
                var row = (int)Math.Round((240 - p.y * 2.38) / CellHeight, MidpointRounding.AwayFromZero);
                var key = row * 1000 + column;
                if (cells.TryGetValue(key, out var existing) && existing.depth >= depth) continue;
                var light = Math.Max(0, -(p.nx * co + p.nz * si) * 0.35 + p.ny * 0.38 + (p.nz * co - p.nx * si) * 0.70);
                cells[key] = (depth, light);
            }
            var list = new List<Cell>(cells.Count);
            foreach (var (key, value) in cells)
            {
                int row = key / 1000, column = key % 1000;
                var set = value.light > 0.35 ? bright : dim;
                var glyph = set[((column * 3 + row) % 4 + 4) % 4];
                var alpha = (byte)Math.Min(255, (int)(132 + 180 * value.light));
                list.Add(new Cell(row, column, glyph, alpha));
            }
            frames[f] = list;
        }
        return frames;
    }
}
