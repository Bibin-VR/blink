// Decides whether the owner is really there. These are the rules of macos/app/Face.swift: keep the two in step.
namespace Blink;

/// <summary>Where a face is, as shares of the picture.</summary>
public readonly record struct Box(double X, double Y, double Width, double Height)
{
    /// <summary>How much two boxes overlap, 0 to 1.</summary>
    public double Overlap(Box other)
    {
        double w = Math.Min(X + Width, other.X + other.Width) - Math.Max(X, other.X);
        double h = Math.Min(Y + Height, other.Y + other.Height) - Math.Max(Y, other.Y);
        double shared = w > 0 && h > 0 ? w * h : 0;
        return shared / (Width * Height + other.Width * other.Height - shared);
    }
}

/// <summary>What one camera picture says about the nearest face in it.</summary>
/// <param name="Print">The face as a list of numbers, scaled to length 1. Null if nobody asked for it.</param>
/// <param name="Openness">Eye height divided by the distance from the eyes to the nose.</param>
public sealed record FaceReading(float[]? Print, double Openness, Box Box);

/// <summary>One scan of the owner's face. The same face looks different in dim light or with glasses, so there can be a few.</summary>
/// <param name="ClosedBelow">Eyes count as closed below this openness.</param>
public sealed record Scan(float[] Print, double ClosedBelow, DateTime? Date = null);

public static class Faces
{
    public static float[] Unit(float[] v)
    {
        float length = MathF.Sqrt(v.Sum(x => x * x));
        return length > 0 ? v.Select(x => x / length).ToArray() : v;
    }

    /// <summary>0 is the same picture, about 1 is an unrelated face.</summary>
    public static double Distance(float[] a, float[] b) => a.Length == b.Length ? 1 - a.Zip(b, (x, y) => (double)(x * y)).Sum() : 2;
}

public sealed class Owner
{
    public const int MostScans = 3;

    /// <summary>
    /// How far a new scan may be from the first one. Scans taken in the dark are further away, and those let strangers in.
    /// Measured on the Mac with Apple's face model. Another model needs its own number.
    /// </summary>
    public const double Alike = 0.35;

    public List<Scan> Scans { get; } = new();

    /// <summary>
    /// Adds a scan, or replaces the one with that number. Returns how far it is from the first of the others (or, without
    /// others, from the one it replaces), or null if that is too far and it was not taken.
    /// </summary>
    public double? Add(Scan scan, int number)
    {
        Scan? first = Scans.Where((_, i) => i != number).FirstOrDefault() ?? Scans.FirstOrDefault();
        double apart = first is null ? 0 : Faces.Distance(scan.Print, first.Print);
        if (apart > Alike) return null;
        if (number < Scans.Count) Scans[number] = scan;
        else Scans.Add(scan);
        return apart;
    }
}

/// <summary>Blink: this is the owner's face, now waiting for a blink.</summary>
public enum Phase { Looking, Blink, Owner }

/// <summary>Lets the owner in after seeing their face, a blink, and their face again, without losing the face in between.</summary>
public sealed class Judge
{
    private const int Sure = 2;  // matching pictures before a blink counts; the face is checked twice more during and after the blink
    private readonly Owner owner;
    private readonly double limit;
    private (Box Box, double Time)? last;
    private int known, sincePrint, shutPictures;
    private int nearest;   // the scan that looks most like this face
    private double? shutAt;
    private bool shutFits;
    private double level;  // how open the eyes were just before, as a running average

    public Judge(Owner owner, double limit) => (this.owner, this.limit) = (owner, limit);

    /// <summary>Closed means below the owner's own limit, and also a sharp drop from just before: tilting a photo is a slow change.</summary>
    private bool IsShut(double openness) => openness < Math.Min(owner.Scans[nearest].ClosedBelow, level > 0 ? level * 0.65 : 1);

    /// <summary>
    /// Describing a face is slow, so it is done only when it matters: until the face is known, when the eyes have closed,
    /// when they open again, and every twelfth picture in between.
    /// </summary>
    public bool WantsPrint(double openness)
    {
        if (known < Sure || sincePrint >= 11) return true;
        return IsShut(openness) ? shutPictures >= 1 && !shutFits : shutAt is not null;
    }

    public Phase Add(FaceReading r, double time)
    {
        bool shut = IsShut(r.Openness), described = r.Print is not null;
        double[] all = described ? owner.Scans.Select(s => Faces.Distance(r.Print!, s.Print)).ToArray() : Array.Empty<double>();
        double distance = described ? all.Min() : 0;
        bool sameFace = last is not { } before || (time - before.Time < 0.4 && before.Box.Overlap(r.Box) > 0.5);
        last = (r.Box, time);
        sincePrint = described ? 0 : sincePrint + 1;
        bool misfit = described && distance > (shut ? limit + 0.1 : limit);  // closed eyes change a face a little
        if (!sameFace || misfit || time - shutAt > 1.5) (known, shutAt, shutPictures, shutFits, level) = (0, null, 0, false, 0);
        if (misfit) return Phase.Looking;
        if (!shut && described) nearest = Array.IndexOf(all, distance);
        if (!shut) level = level == 0 ? r.Openness : level * 0.8 + r.Openness * 0.2;
        if (shut)
        {
            if (known < Sure) return Phase.Looking;
            shutAt ??= time;
            shutPictures++;
            if (described) shutFits = true;
        }
        else if (shutAt is not null)
        {
            // A blink counts only if the face was checked while the eyes were closed, and again now that they are open.
            if (!shutFits) (shutAt, shutPictures) = (null, 0);
            else if (described) return Phase.Owner;
        }
        else if (described) known++;
        return known >= Sure ? Phase.Blink : Phase.Looking;
    }
}

/// <summary>The setup scan: the face first, then three blinks to learn how the owner's eyes look when closed.</summary>
public sealed class Enrolment
{
    public const int Pictures = 60;  // about 4 seconds
    private List<float[]> prints = new();
    private List<double> opens = new(), dips = new();
    private double usual;
    private double? dip;
    private int sincePrint;

    /// <summary>The scan so far. It is complete when <see cref="IsDone"/> is true.</summary>
    public float[] Print { get; private set; } = Array.Empty<float>();
    public double ClosedBelow { get; private set; }
    public double FaceShare => (double)prints.Count / Pictures;
    public int Blinks => dips.Count;
    public bool IsDone => dips.Count == 3;
    private bool FaceDone => prints.Count == Pictures;
    public bool WantsPrint => !FaceDone || sincePrint >= 5;

    public void Add(FaceReading r)
    {
        if (IsDone) return;
        sincePrint = r.Print is null ? sincePrint + 1 : 0;
        if (r.Print is not null && prints.Count > 0 && Faces.Distance(r.Print, Print) > 0.35)
        {
            if (!FaceDone) (prints, opens, Print) = (new(), new(), Array.Empty<float>());  // someone else, or a very different angle: start over
            return;
        }
        if (!FaceDone)
        {
            if (r.Print is null) return;
            prints.Add(r.Print);
            opens.Add(r.Openness);
            Print = Faces.Unit(r.Print.Select((_, i) => prints.Sum(p => p[i])).ToArray());
            if (FaceDone) usual = opens.Order().ElementAt(opens.Count / 2);
        }
        else if (r.Openness < usual * 0.65) dip = Math.Min(dip ?? 1, r.Openness);
        else if (dip is { } low && r.Openness > usual * 0.8)
        {
            dips.Add(low);
            dip = null;
            ClosedBelow = (usual + dips.Order().ElementAt(dips.Count / 2)) / 2;
        }
    }
}
