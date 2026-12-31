// Reads faces with Apple's Vision framework, and decides whether the owner is really there.
import AVFoundation
import Vision

/// What one camera picture says about the nearest face in it.
struct FaceReading {
    var print: [Float]?   // Apple's description of the face: 128 numbers, scaled to length 1. nil if nobody asked for it
    var openness: Double  // eye height divided by the distance from the eyes to the nose
    var box: CGRect       // where the face is, as shares of the picture
}

/// One scan of the owner's face. The same face looks different in dim light or with glasses, so there can be a few.
struct Scan: Codable {
    var print: [Float]
    var closedBelow: Double  // eyes count as closed below this openness
    var date: Date?          // unknown for a scan from the versions that could save only one
}

/// The owner, from the setup scans.
struct Owner: Codable {
    static let mostScans = 3
    /// How far a new scan may be from the first one. Scans taken in the dark are further away, and those let strangers in: in
    /// tests with 1 in 300 of them, and with 1 in 20,000 of the scans that keep to this.
    static let alike = 0.35
    var password: String
    var scans: [Scan]

    init(password: String, scans: [Scan]) { (self.password, self.scans) = (password, scans) }
    init(from decoder: Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        password = try saved.decode(String.self, forKey: .password)
        scans = try saved.decodeIfPresent([Scan].self, forKey: .scans) ?? [Scan(from: decoder)]  // older versions kept one scan next to the password
    }

    /// Adds a scan, or replaces the one with that number. Returns how far it is from the first of the others (or, without
    /// others, from the one it replaces), or nil if that is too far and it was not taken.
    mutating func add(_ new: Scan, at number: Int) -> Double? {
        let first = scans.indices.first { $0 != number } ?? scans.indices.first, apart = first.map { distance(new.print, scans[$0].print) } ?? 0
        guard apart <= Self.alike else { return nil }
        if number < scans.count { scans[number] = new } else { scans.append(new) }
        return apart
    }
}

func unit(_ v: [Float]) -> [Float] {
    let length = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
    return length > 0 ? v.map { $0 / length } : v
}

/// 0 is the same picture, about 1 is an unrelated face.
func distance(_ a: [Float], _ b: [Float]) -> Double {
    a.count == b.count ? 1 - Double(zip(a, b).reduce(Float(0)) { $0 + $1.0 * $1.1 }) : 2
}

/// How much two boxes overlap, 0 to 1.
func overlap(_ a: CGRect, _ b: CGRect) -> Double {
    let both = a.intersection(b), shared = both.isNull ? 0 : both.width * both.height
    return Double(shared / (a.width * a.height + b.width * b.height - shared))
}

/// How bright a picture from the camera is, 0 to 1, from every 16th dot of every 16th line.
func brightness(_ image: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(image, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
    // Cameras give the brightness as a layer of its own, or mixed with the colours: every 2nd byte, or the green of 4.
    let flat = CVPixelBufferGetPlaneCount(image) == 0, kind = CVPixelBufferGetPixelFormatType(image)
    let step = !flat ? 1 : kind == kCVPixelFormatType_32BGRA ? 4 : 2, first = !flat || kind == kCVPixelFormatType_422YpCbCr8_yuvs ? 0 : 1
    guard let start = flat ? CVPixelBufferGetBaseAddress(image) : CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return 0 }
    let dots = start.assumingMemoryBound(to: UInt8.self) + first, line = flat ? CVPixelBufferGetBytesPerRow(image) : CVPixelBufferGetBytesPerRowOfPlane(image, 0)
    var sum = 0, count = 0
    for y in stride(from: 0, to: CVPixelBufferGetHeight(image), by: 16) {
        for x in stride(from: 0, to: CVPixelBufferGetWidth(image), by: 16) { sum += Int(dots[y * line + x * step]); count += 1 }
    }
    return Double(sum) / Double(max(count, 1)) / 255
}

func center(_ p: [CGPoint]) -> CGPoint {
    CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
}

/// The same picture in plain memory. Vision would otherwise shrink it on the graphics chip, which can take seconds just after
/// the screen comes on. Nothing is copied, so `image` has to stay locked for as long as the result is used.
func plain(_ image: CVPixelBuffer) -> CVPixelBuffer? {
    let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image), format = CVPixelBufferGetPixelFormatType(image)
    let planes = 0..<CVPixelBufferGetPlaneCount(image)
    var same: CVPixelBuffer?
    if planes.isEmpty, let bytes = CVPixelBufferGetBaseAddress(image) {
        CVPixelBufferCreateWithBytes(nil, width, height, format, bytes, CVPixelBufferGetBytesPerRow(image), nil, nil, nil, &same)
    } else {
        var bytes = planes.map { CVPixelBufferGetBaseAddressOfPlane(image, $0) }, rows = planes.map { CVPixelBufferGetBytesPerRowOfPlane(image, $0) }
        var widths = planes.map { CVPixelBufferGetWidthOfPlane(image, $0) }, heights = planes.map { CVPixelBufferGetHeightOfPlane(image, $0) }
        CVPixelBufferCreateWithPlanarBytes(nil, width, height, format, nil, 0, planes.count, &bytes, &widths, &heights, &rows, nil, nil, nil, &same)
    }
    if let same = same { CVBufferPropagateAttachments(image, same) }
    return same
}

/// Reads the nearest face in a run of pictures. Finding a face takes 75 ms on this Mac, so it is found once and then
/// followed, which takes 25 ms. Describing it takes 40 ms more, so that happens only when asked for.
/// It all runs on the processor, which is faster here than the graphics chip and does not switch the second one on.
final class FaceReader {
    // Vision can describe a face well enough to recognise it, but Apple keeps that request private,
    // so it is looked up by name. `works` turns false if a macOS upgrade removes it.
    private static let describer = NSClassFromString("VNCreateFaceprintRequest") as? NSObject.Type
    static let works = describer?.instancesRespond(to: NSSelectorFromString("setInputFaceObservations:")) == true
        && VNFaceObservation.instancesRespond(to: NSSelectorFromString("faceprint"))
        && VNFaceObservation.instancesRespond(to: NSSelectorFromString("unalignedBoundingBox"))

    private var found: (box: CGRect, middle: CGPoint, size: CGFloat)?  // the face and its landmarks when it was found
    private var next: CGRect?  // where to look for it in the next picture

    /// Call this when it is the wrong face, so the next picture is searched again.
    func forget() { (found, next) = (nil, nil) }

    /// `wanted` gets the openness of the eyes and says whether to describe the face as well.
    func read(_ image: CVPixelBuffer, describe wanted: (Double) -> Bool) -> FaceReading? {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let handler = VNImageRequestHandler(cvPixelBuffer: plain(image) ?? image)
        if next == nil {
            let find = VNDetectFaceRectanglesRequest()
            find.usesCPUOnly = true
            try? handler.perform([find])
            // The public box is already lined up with the face. Handing that one back in lines it up twice, and the face
            // then looks like someone else's (0.16 off). The tight box from before gives exactly the same result as a new search.
            let nearest = find.results?.max { $0.boundingBox.height < $1.boundingBox.height }
            next = Self.works ? (nearest?.value(forKey: "unalignedBoundingBox") as? NSValue)?.rectValue : nil
        }
        guard let box = next, box.height > 0.16 else { forget(); return nil }  // smaller: further away than about 1.3 m
        let marks = VNDetectFaceLandmarksRequest()
        marks.inputFaceObservations = [VNFaceObservation(requestRevision: VNDetectFaceRectanglesRequestRevision3, boundingBox: box, roll: nil, yaw: nil)]
        marks.usesCPUOnly = true
        try? handler.perform([marks])
        let size = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        guard let face = marks.results?.first, let parts = face.landmarks, let openness = Self.openness(parts, size),
              let points = parts.allPoints?.pointsInImage(imageSize: CGSize(width: 1, height: 1)), !points.isEmpty else { forget(); return nil }
        follow(points, from: box)
        return FaceReading(print: wanted(openness) ? Self.describe(face, handler) : nil, openness: openness, box: box)
    }

    /// Works out where the face will be in the next picture, from how its landmarks moved since it was found.
    private func follow(_ points: [CGPoint], from box: CGRect) {
        let middle = center(points), size = (points.map { pow($0.x - middle.x, 2) + pow($0.y - middle.y, 2) }.reduce(0, +) / CGFloat(points.count)).squareRoot()
        let start = found ?? (box, middle, size), grown = size / start.size
        found = start
        let w = start.box.width * grown, h = start.box.height * grown
        next = CGRect(x: middle.x + (start.box.midX - start.middle.x) * grown - w / 2, y: middle.y + (start.box.midY - start.middle.y) * grown - h / 2, width: w, height: h)
    }

    private static func describe(_ face: VNFaceObservation, _ handler: VNImageRequestHandler) -> [Float]? {
        guard let request = describer?.init() as? VNImageBasedRequest else { return nil }
        request.setValue([face], forKey: "inputFaceObservations")
        request.usesCPUOnly = true
        guard (try? handler.perform([request])) != nil,
              let faceprint = (request.results?.first as? VNFaceObservation)?.value(forKey: "faceprint") as? NSObject,
              let data = faceprint.value(forKey: "descriptorData") as? Data, data.count == 512 else { return nil }
        return unit(data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) })
    }

    /// Measured against the nose and not the eye's width, because tilting a photo shrinks eye height against eye width
    /// and would look like a blink. In tests, a tilted photo stayed at 97% or more and real blinks fell to 6-34%.
    private static func openness(_ marks: VNFaceLandmarks2D, _ size: CGSize) -> Double? {
        func height(_ p: [CGPoint]) -> CGFloat {  // across the line between the eye's corners
            let l = p.min { $0.x < $1.x }!, r = p.max { $0.x < $1.x }!, width = max(hypot(r.x - l.x, r.y - l.y), 0.001)
            let off = p.map { ((r.x - l.x) * ($0.y - l.y) - (r.y - l.y) * ($0.x - l.x)) / width }
            return off.max()! - off.min()!
        }
        let parts = [marks.leftEye, marks.rightEye, marks.nose].compactMap { $0?.pointsInImage(imageSize: size) }.filter { !$0.isEmpty }
        guard parts.count == 3 else { return nil }
        let eyes = center([center(parts[0]), center(parts[1])]), nose = center(parts[2]), length = hypot(nose.x - eyes.x, nose.y - eyes.y)
        return length > 0 ? Double((height(parts[0]) + height(parts[1])) / 2 / length) : nil
    }

    /// Loads Apple's models ahead of time, so the first look does not have to.
    static func warmUp() {
        var blank: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 480, kCVPixelFormatType_32BGRA, nil, &blank)
        guard let image = blank else { return }
        let reader = FaceReader()
        _ = reader.read(image) { _ in true }  // finds nothing, but loads the finder
        reader.next = CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4)
        _ = reader.read(image) { _ in true }  // loads the rest
    }
}

/// Lets the owner in after seeing their face, a blink, and their face again, without losing the face in between.
struct Judge {
    enum Phase { case looking, blink, owner }  // blink: this is the owner's face, now waiting for a blink
    let owner: Owner, limit: Double
    static let sure = 2  // matching pictures before a blink counts; the face is checked twice more during and after the blink
    private(set) var faces = 0, matches = 0, closest = 2.0, narrowest = 9.0, misfit = false
    private var last: (box: CGRect, time: Double)?
    private var known = 0, sincePrint = 0, shutAt: Double?, shutPictures = 0, shutFits = false
    private var level = 0.0  // how open the eyes were just before, as a running average
    private var firstAt: Double?
    private var nearest = 0  // the scan that looks most like this face
    private(set) var knownAfter: Double?  // seconds until the face was known, for the log
    private var light = 0.0  // how bright the pictures are, for the log
    private let asked = Date()  // when the camera was asked for pictures
    private var cameraTook: Double?  // seconds until the first one came, for the log

    init(owner: Owner, limit: Double) { (self.owner, self.limit) = (owner, limit) }

    /// Closed means below the owner's own limit, and also a sharp drop from just before: tilting a photo is a slow change.
    private func isShut(_ openness: Double) -> Bool { openness < min(owner.scans[nearest].closedBelow, level > 0 ? level * 0.65 : 1) }

    /// Describing a face is slow, so it is done only when it matters: until the face is known, when the eyes have closed,
    /// when they open again, and every twelfth picture in between.
    func wantsPrint(_ openness: Double) -> Bool {
        if known < Self.sure || sincePrint >= 11 { return true }
        return isShut(openness) ? shutPictures >= 1 && !shutFits : shutAt != nil
    }

    mutating func look(at image: CVPixelBuffer, with reader: FaceReader, _ time: Double) -> Phase {
        cameraTook = cameraTook ?? -asked.timeIntervalSinceNow
        light = light == 0 ? brightness(image) : light * 0.9 + brightness(image) * 0.1
        guard let reading = reader.read(image, describe: { self.wantsPrint($0) }) else { return .looking }
        let phase = add(reading, at: time)
        if misfit { reader.forget() }
        return phase
    }

    mutating func add(_ r: FaceReading, at time: Double) -> Phase {
        let shut = isShut(r.openness), all = r.print.map { new in owner.scans.map { distance(new, $0.print) } }, d = all?.min()
        let sameFace = last.map { time - $0.time < 0.4 && overlap($0.box, r.box) > 0.5 } ?? true
        last = (r.box, time)
        firstAt = firstAt ?? time
        faces += 1
        sincePrint = d == nil ? sincePrint + 1 : 0
        misfit = d.map { $0 > (shut ? limit + 0.1 : limit) } ?? false  // closed eyes change a face a little
        if let d = d { closest = min(closest, d) }
        if !sameFace || misfit || shutAt.map({ time - $0 > 1.5 }) == true { (known, shutAt, shutPictures, shutFits, level) = (0, nil, 0, false, 0) }
        if misfit { return .looking }
        if !shut, let d = d { nearest = all!.firstIndex(of: d)! }
        if !shut { level = level == 0 ? r.openness : level * 0.8 + r.openness * 0.2 }
        if d != nil { matches += 1 }
        if known >= Self.sure { narrowest = min(narrowest, r.openness) }
        if shut {
            guard known >= Self.sure else { return .looking }
            shutAt = shutAt ?? time
            shutPictures += 1
            if d != nil { shutFits = true }
        } else if shutAt != nil {
            // A blink counts only if the face was checked while the eyes were closed, and again now that they are open.
            if shutFits { if d != nil { return .owner } } else { (shutAt, shutPictures) = (nil, 0) }
        } else if d != nil { known += 1 }
        if known >= Self.sure, knownAfter == nil { knownAfter = time - firstAt! }
        return known >= Self.sure ? .blink : .looking
    }

    /// Why a look ended without letting anyone in.
    var reason: String { !sawSomeone ? "No face seen" : matches < Self.sure ? "Face not recognised" : "No blink seen" }
    /// Someone was there, and not just passing by: about a second of pictures with a face.
    var sawSomeone: Bool { faces >= 15 }
    var numbers: String {
        String(format: "%d faces, %d matched, closest %.2f to scan %d of %d, limit %.2f, eyes %.2f, narrowest %.2f, closed below %.2f, light %.0f%%, ", faces, matches, closest, nearest + 1, owner.scans.count, limit, level, narrowest, owner.scans[nearest].closedBelow, light * 100)
            + (cameraTook.map { String(format: "camera after %.1f s", $0) } ?? "no picture came")
    }
}

/// The setup scan: the face first, then three blinks to learn how the owner's eyes look when closed.
struct Enrolment {
    enum Step: Equatable { case face(Double), blinks(Int), done }
    private(set) var step = Step.face(0), print: [Float] = [], closedBelow = 0.0, misfit = false
    private var prints: [[Float]] = [], opens: [Double] = [], usual = 0.0, dip: Double?, dips: [Double] = [], sincePrint = 0
    static let pictures = 60  // about 4 seconds

    var wantsPrint: Bool { if case .face = step { return true } else { return sincePrint >= 5 } }

    mutating func add(_ r: FaceReading) {
        sincePrint = r.print == nil ? sincePrint + 1 : 0
        misfit = r.print.map { !prints.isEmpty && distance($0, print) > 0.35 } ?? false
        if misfit {
            if case .face = step { self = Enrolment(); misfit = true }  // someone else, or a very different angle: start over
            return
        }
        switch step {
        case .face:
            guard let new = r.print else { return }
            prints.append(new)
            opens.append(r.openness)
            print = unit(new.indices.map { i in prints.reduce(Float(0)) { $0 + $1[i] } })
            step = .face(Double(prints.count) / Double(Self.pictures))
            if prints.count == Self.pictures { usual = opens.sorted()[opens.count / 2]; step = .blinks(0) }
        case .blinks:
            if r.openness < usual * 0.65 { dip = min(dip ?? 1, r.openness) } else if let d = dip, r.openness > usual * 0.8 {
                dips.append(d)
                dip = nil
                closedBelow = (usual + dips.sorted()[dips.count / 2]) / 2
                step = dips.count == 3 ? .done : .blinks(dips.count)
            }
        case .done: break
        }
    }
}

/// The Mac's own camera. Plug-in and virtual cameras are ignored, because they could play back a recording.
final class FaceCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    /// The live picture for the setup window. Made before the camera starts: attaching it later crashes AVFoundation.
    private(set) var preview: AVCaptureVideoPreviewLayer?
    // On and off have a queue of their own. Behind the pictures, "off" never got its turn and the camera stayed on.
    private let power = DispatchQueue(label: "camera power", qos: .userInteractive)
    private let pictures = DispatchQueue(label: "camera pictures", qos: .userInteractive)
    private var onPicture: ((FaceReader, CVPixelBuffer, Double) -> Void)?, reader = FaceReader()  // used on the pictures queue only
    private let guardian = NSLock()
    private var heard: Date?  // when the last picture came, or when the camera was switched on
    private var came = 0, reading = false  // pictures since it was switched on; one is being read right now

    /// Gets the camera ready without switching it on. Returns false without permission or a camera.
    @discardableResult func prepare(preview wanted: Bool = false) -> Bool {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return false }
        guard session.inputs.isEmpty else { return true }
        let output = AVCaptureVideoDataOutput()
        output.setSampleBufferDelegate(self, queue: pictures)
        output.videoSettings = [:]  // the camera's own format; for any other, macOS converts every picture on the graphics chip (see `plain`)
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified),
              let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input), session.canAddOutput(output) else { return false }
        session.beginConfiguration()
        session.addInput(input)
        session.addOutput(output)
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        if wanted { preview = AVCaptureVideoPreviewLayer(session: session) }
        session.commitConfiguration()
        preview?.connection?.automaticallyAdjustsVideoMirroring = false
        preview?.connection?.isVideoMirrored = true  // like a mirror
        return true
    }

    var isOn: Bool { session.isRunning }
    /// It is on, but no pictures come: says so for the log, or returns nil. The first one takes 1.7 seconds, or 3 when the
    /// lid has just been opened, because the camera wakes up late then. The rest come 30 times a second.
    func silence(firstWithin patience: Double) -> String? {
        guardian.lock(); defer { guardian.unlock() }
        guard let heard = heard, !reading, -heard.timeIntervalSinceNow > (came > 0 ? 1 : patience) else { return nil }
        return String(format: "no picture for %.1f s, %d came before", -heard.timeIntervalSinceNow, came)
    }
    private func hear(_ time: Date?, ifSilent: Bool = false) {
        guardian.lock(); defer { guardian.unlock() }
        if !(ifSilent && heard != nil) { (heard, came) = (time, 0) }
    }

    /// Switches the camera on. It needs 1.7 seconds for the first picture. Pictures are ignored until someone watches.
    @discardableResult func on(preview wanted: Bool = false) -> Bool {
        guard prepare(preview: wanted) else { return false }
        hear(Date(), ifSilent: true)
        power.async { if !self.session.isRunning { self.session.startRunning() } }
        return true
    }

    /// `onPicture` runs on the camera's own queue.
    func watch(_ onPicture: @escaping (FaceReader, CVPixelBuffer, Double) -> Void) {
        pictures.async { (self.onPicture, self.reader) = (onPicture, FaceReader()) }
    }

    /// Stops watching, but leaves the camera on.
    func rest() { pictures.async { self.onPicture = nil } }

    /// On and watching. Returns false if there is no usable camera.
    func start(preview wanted: Bool = false, _ onPicture: @escaping (FaceReader, CVPixelBuffer, Double) -> Void) -> Bool {
        guard on(preview: wanted) else { return false }
        watch(onPicture)
        return true
    }

    func stop() {
        rest()
        hear(nil)
        power.async { self.session.stopRunning() }
    }

    func captureOutput(_: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from _: AVCaptureConnection) {
        guardian.lock()
        if heard != nil { (heard, came, reading) = (Date(), came + 1, true) }
        guardian.unlock()
        defer {
            guardian.lock()
            reading = false
            if heard != nil { heard = Date() }  // the time it took to read the picture does not count
            guardian.unlock()
        }
        let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds, age = CMClockGetTime(CMClockGetHostTimeClock()).seconds - time
        // A picture that waited in line is skipped, so a blink is seen when it happens and not later.
        guard age < 0.15, let onPicture = onPicture, let image = CMSampleBufferGetImageBuffer(buffer) else { return }
        autoreleasepool { onPicture(reader, image, time) }
    }
}
