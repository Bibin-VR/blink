// Blink for Windows, under development. It cannot unlock a PC yet.
//   blink --check   tests the match and blink rules, with the same cases as on the Mac
using Blink;

if (!args.Contains("--check"))
{
    Console.WriteLine("Blink for Windows is under development and cannot unlock this PC yet. `blink --check` tests its rules.");
    return 0;
}

int broken = 0;
void Expect(bool holds, string rule)
{
    if (holds) return;
    Console.WriteLine($"BROKEN: {rule}");
    broken++;
}

// A face at distance `d` from the owner's.
FaceReading Face(double d, double openness = 0.3, double x = 0.3)
{
    double along = 1 - d, across = Math.Sqrt(1 - along * along);
    return new(new[] { (float)along, (float)(d > 0.5 ? -across : across) }, openness, new Box(x, 0.3, 0.3, 0.5));
}
FaceReading[] Many(int n, FaceReading r) => Enumerable.Repeat(r, n).ToArray();
Owner With(params Scan[] scans) { var o = new Owner(); o.Scans.AddRange(scans); return o; }
FaceReading[] Row(params FaceReading[][] parts) => parts.SelectMany(p => p).ToArray();

Scan one = new(new[] { 1f, 0f }, 0.2), dimmer = new(Face(0.3).Print!, 0.12);

// Like the camera: 30 pictures a second, and the face is described only when the judge asks.
bool Passes(FaceReading[] pictures, double step = 1.0 / 30, params Scan[] scans)
{
    var judge = new Judge(With(scans.Length > 0 ? scans : new[] { one }), 0.25);
    return pictures.Select((p, i) => judge.Add(judge.WantsPrint(p.Openness) ? p : p with { Print = null }, i * step)).Any(phase => phase == Phase.Owner);
}

FaceReading[] open = Many(10, Face(0.1)), shut = Many(4, Face(0.15, 0.1)), other = Many(10, Face(0.6)), otherShut = Many(4, Face(0.6, 0.1));
Expect(Passes(Row(open, shut, open)), "the owner, with a blink, must get in");
Expect(Passes(Row(open, Many(2, Face(0.15, 0.1)), open)), "a quick blink of two pictures is enough");
Expect(Passes(Row(other, open, shut, open)), "the owner, after someone else walked past");
Expect(!Passes(Many(300, Face(0.1))), "a photo that never blinks");
Expect(!Passes(Row(open, Many(1, Face(0.15, 0.1)), open)), "a flicker of one picture is not a blink");
var away = Enumerable.Range(0, 20).Select(i => Face(0.1, 0.3 - 0.0075 * i)).ToArray();  // eyes look narrower and narrower, down to half
Expect(!Passes(Row(open, away, away.Reverse().ToArray(), open)), "a photo tilted away and back is not a blink");
Expect(!Passes(Row(Many(150, Face(0.15, 0.1)), open)), "asleep, eyes closed");
Expect(!Passes(Row(open, Many(60, Face(0.15, 0.1)), open)), "eyes closed for 2 seconds is not a blink");
Expect(!Passes(Row(other, otherShut, other)), "someone else, blinking");
Expect(!Passes(Row(open, otherShut, open)), "someone else blinking between two views of the owner's photo");
Expect(!Passes(Row(open, Many(4, Face(0.6)), otherShut, Many(4, Face(0.6)), open)), "someone else taking over between two checks");
Expect(!Passes(Row(open, Many(4, Face(0.15, 0.1, 0)), open)), "the face jumped to another place during the blink");
Expect(!Passes(Row(open, shut, open), 0.5), "too few pictures to follow one face");
Expect(Faces.Distance(new[] { 1f, 0f }, new[] { 1f, 0f, 0f }) == 2, "faces that cannot be compared never match");

FaceReading[] dimOpen = Many(10, Face(0.45)), dimShut = Many(4, Face(0.45, 0.08));  // 0.45 from the first scan, but close to the dimmer one
Expect(!Passes(Row(dimOpen, dimShut, dimOpen)), "in dim light, one scan is not enough");
Expect(Passes(Row(dimOpen, dimShut, dimOpen), 1.0 / 30, one, dimmer), "in dim light, the owner gets in with a scan for it");
Expect(Passes(Row(open, shut, open), 1.0 / 30, dimmer, one), "with more scans, the closest one counts, also for how closed eyes look");
Expect(!Passes(Row(dimOpen, Many(4, Face(0.45, 0.15)), dimOpen), 1.0 / 30, one, dimmer), "eyes that are not closed for the scan that fits");
Expect(!Passes(Row(other, otherShut, other), 1.0 / 30, one, dimmer, dimmer), "someone else, with three scans saved");

var owner = With(one);
Expect(owner.Add(new Scan(Face(0.4).Print!, 0.2), 1) is null && owner.Scans.Count == 1, "a scan that is too different, as in the dark, is refused");
Expect(owner.Add(dimmer, 1) is not null && owner.Add(one, 2) is not null && owner.Scans.Count == Owner.MostScans, "three scans can be saved");
Expect(owner.Add(new Scan(Face(0.6).Print!, 0.2), 2) is null && owner.Scans[2] == one, "a refused scan leaves the old one as it was");
Expect(owner.Add(dimmer, 2) is not null && owner.Scans.Count == 3 && owner.Scans[2] == dimmer, "a scan can be taken again");

var scan = new Enrolment();
void Show(params FaceReading[][] parts) { foreach (var r in Row(parts)) scan.Add(scan.WantsPrint ? r : r with { Print = null }); }
Show(Many(10, Face(0.6)), Many(Enrolment.Pictures + 1, Face(0.1)));  // the first of these restarts the scan
Expect(scan.FaceShare == 1 && scan.Blinks == 0 && Faces.Distance(scan.Print, Face(0.1).Print!) < 0.01, "someone else at the start is dropped from the scan");
Show(shut, open, shut, open, shut, open);
Expect(scan.IsDone && scan.ClosedBelow is > 0.15 and < 0.25, "three blinks finish the scan");

Console.WriteLine(broken == 0 ? "all rules hold" : $"{broken} broken");
return broken == 0 ? 0 : 1;
