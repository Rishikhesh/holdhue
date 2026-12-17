// holdhue: your MacBook reads the color of what you hold up to its screen, with the camera off.
//
// Hold something flat against the top of the screen. The screen lights it with bright white, goes black for a
// moment, then lights it again, while the light sensor next to the camera reads each step. The difference between
// the white and black readings is the screen's light bounced back off the object, so the room's own light cancels
// out. That bounced light becomes a color, which fills the screen and is copied to the clipboard.
//
// The sensor is the one macOS uses for auto-brightness and True Tone. It has no public API, so this reads it
// through IOKit's HID event system, the same private calls that brightness utilities use. It only reads, and the
// camera is never opened.
//
// Keys (also shown on screen, and clickable):
//   esc    quit                   D  your colors             C  copy as hex, rgb or oklch
//   ?      how it works           M  sound on or off         F  follow on GitHub
//   L      the room's light: brightness and color temperature
//   space  measure now            W  measure your own white (not shown on screen; it ships calibrated)
//
// `holdhue light` instead reads the room's light in Terminal: brightness in lux and color temperature in kelvin.
//   In your colors: click or use the arrow keys to choose, return copies, delete removes.
import AppKit
import AVFAudio          // for the sound effects (AVAudioEngine); nothing here uses the camera
import IOKit
import IOKit.hid
import Metal
import QuartzCore

// MARK: the sensor
typealias P = UnsafeMutableRawPointer
let io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)!
func sym<T>(_ n: String, _ t: T.Type) -> T { unsafeBitCast(dlsym(io, n)!, to: T.self) }
let create       = sym("IOHIDEventSystemClientCreate", (@convention(c) (P?) -> P?).self)
let copyServices = sym("IOHIDEventSystemClientCopyServices", (@convention(c) (P?) -> Unmanaged<CFArray>?).self)
let copyEvent    = sym("IOHIDServiceClientCopyEvent", (@convention(c) (P?, Int64, Int32, Int64) -> P?).self)
let getFloat     = sym("IOHIDEventGetFloatValue", (@convention(c) (P?, Int32) -> Double).self)
let setProp      = sym("IOHIDServiceClientSetProperty", (@convention(c) (P?, CFString, CFTypeRef) -> Bool).self)
let ALS: Int64 = 12                                       // kIOHIDEventTypeAmbientLightSensor
func field(_ i: Int32) -> Int32 { Int32(ALS << 16) | i }  // 7, 8, 9 = CIE X, Y, Z
// Terminal output: bold and dim only in a real terminal, and color swatches in 24-bit color where it's supported.
let tty = isatty(1) != 0
func ansi(_ code: String, _ s: String) -> String { tty ? "\u{1B}[\(code)m\(s)\u{1B}[0m" : s }
func bold(_ s: String) -> String { ansi("1", s) }
func dim(_ s: String) -> String { ansi("2", s) }
func out(_ s: String = "") { print(s); fflush(stdout) }
let SPIN = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
// holdhue light reads the room instead of an object; anything else prints how to use it
let lightMode = CommandLine.arguments.dropFirst().first == "light"
if let a = CommandLine.arguments.dropFirst().first, a != "light" {
  out("usage: holdhue          hold something to the screen and read its color")
  out("       holdhue light    read the room's light: brightness and color temperature")
  exit(a == "-h" || a == "--help" ? 0 : 1)
}
func fail(_ title: String, _ lines: [String], code: Int32) -> Never {
  out("  ✕ " + bold(title)); for l in lines { out("    " + dim(l)) }; out(); exit(code)
}

// First, the lid. When it's closed (a MacBook docked to a monitor), the sensor is covered and the screen is off.
func builtInScreenOn() -> Bool {
  var n: UInt32 = 0
  guard CGGetActiveDisplayList(0, nil, &n) == .success, n > 0 else { return false }
  var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
  guard CGGetActiveDisplayList(n, &ids, &n) == .success else { return false }
  return ids.prefix(Int(n)).contains { CGDisplayIsBuiltin($0) != 0 }
}
if !builtInScreenOn() {
  // wait for it rather than quit, since opening the lid is all it takes
  out("  ↑ " + bold("Open your MacBook's lid"))
  out("    " + dim("holdhue reads the light sensor next to the camera,"))
  out("    " + dim("so the lid has to be open. It starts on its own."))
  out()
  if tty { print("\u{1B}[?25l", terminator: ""); signal(SIGINT) { _ in print("\r\u{1B}[2K\u{1B}[?25h"); exit(130) } }
  var i = 0
  while !builtInScreenOn() {
    if tty { print("\r  " + SPIN[i % SPIN.count] + " " + dim("Waiting for the lid · ctrl-c cancels"), terminator: ""); fflush(stdout) }
    i += 1; usleep(100_000)
  }
  if tty { print("\r\u{1B}[2K\u{1B}[?25h", terminator: "") }
  out("  ✓ Lid open"); out()
  usleep(1_200_000)                                       // give the screen and the sensor a moment to wake
}
// Find the light sensor, preferring one that's already reporting color. In a dark room a True Tone sensor can read
// zero until the screen lights up, so color is checked again once the page is lit (see sawColor).
func findSensor() -> P? {
  guard let client = create(nil), let arr = copyServices(client)?.takeRetainedValue() else { return nil }
  var found: [P] = []
  for i in 0..<CFArrayGetCount(arr) {
    guard let raw = CFArrayGetValueAtIndex(arr, i) else { continue }
    let s = P(mutating: raw)
    _ = setProp(s, "ReportInterval" as CFString, 20_000 as CFNumber)
    if copyEvent(s, ALS, 0, 0) != nil { found.append(s) }
  }
  for _ in 0..<15 {
    for s in found {
      if let e = copyEvent(s, ALS, 0, 0), getFloat(e, field(7)) + getFloat(e, field(8)) + getFloat(e, field(9)) > 0 { return s }
    }
    usleep(40_000)
  }
  return found.first
}
var sensor = findSensor()
if sensor == nil {
  fail("This Mac has no light sensor holdhue can read", ["It needs a MacBook with True Tone:", "MacBook Pro from 2018 on, or MacBook Air from 2019 on."], code: 2)
}
var sawColor = false, noColorShown = false, shownPicks = 0
let debug = ProcessInfo.processInfo.environment["HOLDHUE_DEBUG"] != nil    // HOLDHUE_DEBUG=1 prints each scan's numbers
typealias V3 = (Double, Double, Double)
// a color as a small block in the terminal: 24-bit where the terminal supports it, else the nearest of 256 colors
let trueColor = ["truecolor", "24bit"].contains(ProcessInfo.processInfo.environment["COLORTERM"]?.lowercased() ?? "")
  || ProcessInfo.processInfo.environment["TERM_PROGRAM"] == "iTerm.app"
func swatch(_ c: V3) -> String {
  guard tty else { return "" }
  let (r, g, b) = (Int((c.0 * 255).rounded()), Int((c.1 * 255).rounded()), Int((c.2 * 255).rounded()))
  if trueColor { return "\u{1B}[48;2;\(r);\(g);\(b)m      \u{1B}[0m  " }
  let q = { (v: Int) in v < 48 ? 0 : v < 115 ? 1 : (v - 35) / 40 }
  return "\u{1B}[48;5;\(16 + 36 * q(r) + 6 * q(g) + q(b))m      \u{1B}[0m  "
}
func readXYZ() -> V3? {
  guard let e = copyEvent(sensor, ALS, 0, 0) else { return nil }
  return (getFloat(e, field(7)), getFloat(e, field(8)), getFloat(e, field(9)))
}
func mean(_ a: [V3]) -> V3 { let n = Double(max(a.count, 1)); return (a.reduce(0) { $0 + $1.0 } / n, a.reduce(0) { $0 + $1.1 } / n, a.reduce(0) { $0 + $1.2 } / n) }
func median(_ a: [Double]) -> Double { let s = a.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }

// MARK: color
// The reference white. A scan lights the object with all the light the screen can give. A MacBook screen caps how
// bright a fully white screen can get, and asking for the most reaches that cap at most brightness settings, so the
// light is about the same whatever the setting. `ref` is a white object lit that way, measured on an M5 Max
// MacBook Pro. W measures your own white object instead and remembers it.
var ref: V3 = (641.7, 674.2, 712.8)
if let a = UserDefaults.standard.array(forKey: "holdhue.white") as? [Double], a.count == 3 { ref = (a[0], a[1], a[2]) }
func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
func gam(_ v: Double) -> Double { let c = max(0, min(1, v)); return c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055 }
func rgb(_ d: V3) -> V3 {
  var X = d.0 / ref.0 * 0.9505, Y = d.1 / ref.1, Z = d.2 / ref.2 * 1.089
  let top = max(X / 0.9505, Y, Z / 1.089)
  if top > 1 { X /= top; Y /= top; Z /= top }             // a closer object reads brighter, so cap it at white
  return (gam(3.2406 * X - 1.5372 * Y - 0.4986 * Z), gam(-0.9689 * X + 1.8758 * Y + 0.0415 * Z), gam(0.0557 * X - 0.2040 * Y + 1.0570 * Z))
}
func labOf(_ c: V3) -> V3 {
  let (R, G, B) = (lin(c.0), lin(c.1), lin(c.2))
  let x = (0.4124 * R + 0.3576 * G + 0.1805 * B) / 0.9505, y = 0.2126 * R + 0.7152 * G + 0.0722 * B, z = (0.0193 * R + 0.1192 * G + 0.9505 * B) / 1.089
  func f(_ t: Double) -> Double { t > 0.008856 ? pow(t, 1.0 / 3) : 7.787 * t + 16.0 / 116 }
  return (116 * f(y) - 16, 500 * (f(x) - f(y)), 200 * (f(y) - f(z)))
}
func fromHex(_ h: Int) -> V3 { (Double((h >> 16) & 255) / 255, Double((h >> 8) & 255) / 255, Double(h & 255) / 255) }
func hexOf(_ c: V3) -> String { String(format: "#%02X%02X%02X", Int((c.0 * 255).rounded()), Int((c.1 * 255).rounded()), Int((c.2 * 255).rounded())) }
func oklch(_ c: V3) -> String {
  let (r, g, b) = (lin(c.0), lin(c.1), lin(c.2))
  let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b), m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b), s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
  let L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s, A = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s, B = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
  let h = (atan2(B, A) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
  return String(format: "oklch(%.1f%% %.3f %.1f)", L * 100, hypot(A, B), h)
}
let FORMATS: [(V3) -> String] = [hexOf, { c in "rgb \(Int((c.0 * 255).rounded())) \(Int((c.1 * 255).rounded())) \(Int((c.2 * 255).rounded()))" }, oklch]
var fmt = 0
func oklab(_ c: V3) -> V3 {
  let (r, g, b) = (lin(c.0), lin(c.1), lin(c.2))
  let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b), m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b), s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
  return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s, 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s, 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
}
func fromOklab(_ L: Double, _ a: Double, _ b: Double) -> V3 {
  let l = pow(L + 0.3963377774 * a + 0.2158037573 * b, 3), m = pow(L - 0.1055613458 * a - 0.0638541728 * b, 3), s = pow(L - 0.0894841775 * a - 1.2914855480 * b, 3)
  return (gam(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s), gam(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s), gam(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s))
}
// The text color for a chip: the chip's own hue, very dark or nearly white, whichever reads better on it. On every
// color the worse of the two still has at least 4:1 contrast.
func inkFor(_ c: V3, dark: Bool) -> V3 {
  let (L, a, b) = oklab(c), C = hypot(a, b), h = atan2(b, a)
  let (L2, C2) = dark ? (min(0.3, max(0.2, L - 0.5)), min(C * 0.75, 0.09)) : (0.975, min(C * 0.3, 0.03))
  return fromOklab(L2, C2 * cos(h), C2 * sin(h))
}
func contrast(_ a: V3, _ b: V3) -> Double { let x = luma(a), y = luma(b); return (max(x, y) + 0.05) / (min(x, y) + 0.05) }
func isLight(_ c: V3) -> Bool { contrast(c, inkFor(c, dark: true)) >= contrast(c, inkFor(c, dark: false)) }
func ink(_ c: V3) -> V3 { inkFor(c, dark: isLight(c)) }
func ns(_ c: V3, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: a) }
func luma(_ c: V3) -> Double { 0.2126 * lin(c.0) + 0.7152 * lin(c.1) + 0.0722 * lin(c.2) }
struct Pick { let c: V3; let n: Int; let when: Date }
var picks: [Pick] = []

// MARK: holdhue light
// The sensor's own readings of the room: field 0 is brightness in lux and field 10 its color temperature in
// kelvin, both as macOS computes them for auto-brightness and True Tone. Runs in Terminal, without the fullscreen
// window, so the screen's glow doesn't mix in.
func roomName(_ lux: Double) -> String {
  lux < 1 ? "dark" : lux < 50 ? "dim, like a lamp-lit room" : lux < 300 ? "ordinary indoor light" : lux < 1000 ? "bright, like an office"
    : lux < 10_000 ? "daylight through a window" : "direct sunlight"
}
func tempName(_ k: Double) -> String {
  k < 2400 ? "very warm, like candlelight" : k < 3300 ? "warm white, like a household bulb" : k < 4500 ? "neutral white"
    : k < 6000 ? "daylight white" : "cool, like shade or an overcast sky"
}
// McCamy's formula, for sensors that don't report a temperature themselves
func kelvin(_ c: V3) -> Double {
  let x = c.0 / (c.0 + c.1 + c.2), y = c.1 / (c.0 + c.1 + c.2), n = (x - 0.3320) / (0.1858 - y)
  return 449 * n * n * n + 3525 * n * n + 6823.3 * n + 5520.33
}
// the light's own tint, at full brightness, for the swatch
func tint(_ c: V3) -> V3 {
  let X = c.0 / c.1, Z = c.2 / c.1
  let r = 3.2406 * X - 1.5372 - 0.4986 * Z, g = -0.9689 * X + 1.8758 + 0.0415 * Z, b = 0.0557 * X - 0.2040 + 1.0570 * Z, m = max(r, g, b)
  return (gam(r / m), gam(g / m), gam(b / m))
}
// one reading of the room, smoothed over the last 8 (about a second): lux, kelvin, and the light's own X Y Z
var roomLK: [V3] = [], roomXYZ: [V3] = []
func readRoom() -> (lux: Double, k: Double, c: V3) {
  if let e = copyEvent(sensor, ALS, 0, 0) {
    let c = (getFloat(e, field(7)), getFloat(e, field(8)), getFloat(e, field(9))), k = getFloat(e, field(10))
    roomLK = Array((roomLK + [(getFloat(e, field(0)), k > 0 ? k : kelvin(c), 0)]).suffix(8))
    roomXYZ = Array((roomXYZ + [c]).suffix(8))
  }
  let m = mean(roomLK); return (m.0, m.1, mean(roomXYZ))
}
func lightMeter() -> Never {
  if tty {
    out("  " + bold("holdhue light")); out("    " + dim("The room's light, read by the sensor beside your camera. Ctrl-c quits.")); out()
    print("\u{1B}[?25l", terminator: ""); signal(SIGINT) { _ in print("\n\u{1B}[?25h"); exit(0) }
  }
  var drawn = false
  while true {
    let (lux, k, c) = readRoom(), dark = lux < 1 || c.1 <= 0
    let kText = dark ? "" : String(format: "%.0f K", (k / 50).rounded() * 50)
    if !tty {                                             // piped: one reading, then exit
      if roomLK.count < 8 { usleep(125_000); continue }
      out(String(format: "%.0f lux", lux) + (dark ? "" : "\t" + kText)); exit(0)
    }
    let l1 = (dark ? "        " : swatch(tint(c))) + bold(String(format: "%.0f lux", lux).padding(toLength: 12, withPad: " ", startingAt: 0)) + dim(roomName(lux))
    let l2 = "        " + (dark ? dim("too dark to read its color") : bold(kText.padding(toLength: 12, withPad: " ", startingAt: 0)) + dim(tempName(k)))
    print((drawn ? "\u{1B}[1A\r" : "") + "\u{1B}[2K  " + l1 + "\n\u{1B}[2K  " + l2, terminator: ""); fflush(stdout); drawn = true
    usleep(125_000)
  }
}
if lightMode { lightMeter() }

// MARK: the light (drawn with Metal in extended dynamic range, so it can be brighter than white)
let MSL = """
#include <metal_stdlib>
using namespace metal;
struct U { float swellI, swellR, t, haloI, haloR, breath, scan, pourR, rimI, cx, rimW, peak; float4 bg; float4 pour; float4 mark; };
struct VO { float4 pos [[position]]; };
vertex VO v(uint i [[vertex_id]]) { float2 q[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) }; VO o; o.pos = float4(q[i], 0, 1); return o; }
fragment float4 f(VO in [[stage_in]], constant U& u [[buffer(0)]]) {
  if (u.scan > 0.5) { float b = u.breath * u.peak; return float4(b, b, b, 1); }
  float2 d = in.pos.xy - float2(u.cx, 0);
  float r = length(d);
  float3 col = u.bg.rgb;
  // The light: a wide, soft band coming down from the notch, brighter than white. It's the lamp that lets the sensor
  // notice what's held there. It's wider than it is tall, so it looks like light from the top edge rather than a
  // flash at the camera.
  float2 q = float2(d.x / (u.haloR * 2.6), d.y / u.haloR);
  float hr2 = dot(q, q);
  float g = u.haloI * (exp(-hr2) + 0.18 * exp(-sqrt(hr2) / 2.2));
  // The swell, as something comes close: the same band reaching further down the screen, past the edge of what's
  // held there. It stays off the glass right at the sensor, so its own light can't look like something being there.
  float2 q2 = float2(d.x / (u.swellR * 2.6), d.y / u.swellR);
  float s2 = dot(q2, q2);
  float reach = smoothstep(u.haloR * 0.9, u.haloR * 1.9, length(float2(d.x / 2.6, d.y)));
  g += u.swellI * (exp(-s2) + 0.18 * exp(-sqrt(s2) / 2.2)) * reach;
  if (u.pourR > 0) {
    float th = atan2(d.y, d.x);
    float rr = u.pourR * (1 + 0.025 * sin(5 * th + 1.7 * u.t) + 0.015 * sin(9 * th - 2.3 * u.t));
    col = mix(col, u.pour.rgb, clamp((rr - r) / 1.5 + 0.5, 0.0, 1.0));
    float e = (r - rr) / u.rimW;
    g += u.rimI * exp(-e * e);
  }
  float a = clamp(g * 3.0, 0.0, 1.0);
  col = col * (1 - a) + (1 + g) * a * float3(1.0, 0.985, 0.95);
  return float4(col, 1);
}
"""
final class LightView: NSView {
  let ml = CAMetalLayer()
  let device = MTLCreateSystemDefaultDevice()!
  var queue: MTLCommandQueue!, pipe: MTLRenderPipelineState!
  override init(frame: NSRect) {
    super.init(frame: frame)
    ml.device = device; ml.pixelFormat = .rgba16Float; ml.wantsExtendedDynamicRangeContent = true
    ml.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
    layer = ml; wantsLayer = true
    queue = device.makeCommandQueue()
    let lib = try! device.makeLibrary(source: MSL, options: nil)
    let d = MTLRenderPipelineDescriptor()
    d.vertexFunction = lib.makeFunction(name: "v"); d.fragmentFunction = lib.makeFunction(name: "f")
    d.colorAttachments[0].pixelFormat = .rgba16Float
    pipe = try! device.makeRenderPipelineState(descriptor: d)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func makeBackingLayer() -> CALayer { ml }
  func render(_ u: [Float]) {
    let s = window?.backingScaleFactor ?? 2
    ml.contentsScale = s; ml.drawableSize = CGSize(width: bounds.width * s, height: bounds.height * s)
    guard let dr = ml.nextDrawable(), let cb = queue.makeCommandBuffer() else { return }
    let rp = MTLRenderPassDescriptor()
    rp.colorAttachments[0].texture = dr.texture; rp.colorAttachments[0].loadAction = .clear; rp.colorAttachments[0].storeAction = .store
    guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
    var uu = u
    enc.setRenderPipelineState(pipe); enc.setFragmentBytes(&uu, length: uu.count * 4, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); enc.endEncoding()
    cb.present(dr); cb.commit()
  }
}

// MARK: words, and your colors (the deck)
func label(_ size: CGFloat, _ w: NSFont.Weight = .regular, mono: Bool = false) -> NSTextField {
  let l = NSTextField(labelWithString: "")
  l.font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: w) : NSFont.systemFont(ofSize: size, weight: w)
  l.textColor = NSColor(white: 0.07, alpha: 1); l.alphaValue = 0
  return l
}
func logo(_ ink: String) -> NSImage? {
  let svg = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 64 64' width='64' height='64'><rect width='64' height='64' rx='14' fill='\(ink)'/><path d='M42 22.5A13 13 0 1 0 42 41.5' fill='none' stroke='#ffffff' stroke-width='7' stroke-linecap='round'/></svg>"
  return NSImage(data: Data(svg.utf8))
}
let logoBlack = logo("#111111"), logoWhite = logo("#ffffff")
var DECK_N = 7                       // cards shown in your colors: as many as fit, set once the screen size is known
final class DeckView: NSView {
  var sel = 0
  override func draw(_ r: NSRect) {
    NSColor.white.setFill(); bounds.fill()
    let shown = Array(picks.suffix(DECK_N)), cw: CGFloat = 200, ch: CGFloat = 220, gap: CGFloat = 28
    let x0 = bounds.midX - (CGFloat(shown.count) * (cw + gap) - gap) / 2, y0 = bounds.midY - 110
    for (i, p) in shown.enumerated() {
      let lift: CGFloat = i == sel ? 14 : 0
      let card = NSRect(x: x0 + CGFloat(i) * (cw + gap), y: y0 + lift, width: cw, height: ch + 74)
      let sh = NSShadow(); sh.shadowBlurRadius = 30; sh.shadowOffset = NSSize(width: 0, height: -10); sh.shadowColor = NSColor(white: 0, alpha: 0.12)
      NSGraphicsContext.saveGraphicsState(); sh.set(); NSColor.white.setFill(); card.fill(); NSGraphicsContext.restoreGraphicsState()
      NSColor(srgbRed: p.c.0, green: p.c.1, blue: p.c.2, alpha: 1).setFill()
      NSRect(x: card.minX, y: card.maxY - ch, width: cw, height: ch).fill()
      func t(_ s: String, _ y: CGFloat, _ f: NSFont, _ g: CGFloat) {
        NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: NSColor(white: g, alpha: 1)]).draw(at: NSPoint(x: card.minX + 14, y: card.minY + y))
      }
      t(FORMATS[fmt](p.c), 40, .systemFont(ofSize: fmt == 0 ? 17 : 13, weight: .semibold), 0.07)
      t(String(format: "%04d", p.n), 10, .monospacedSystemFont(ofSize: 11, weight: .regular), 0.65)
    }
    let s = picks.isEmpty ? "No colors yet. Press esc and hold something against the top of the screen." : "Today: \(picks.count) color\(picks.count == 1 ? "" : "s")"
    let a = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: NSColor(white: 0.3, alpha: 1)])
    a.draw(at: NSPoint(x: bounds.midX - a.size().width / 2, y: picks.isEmpty ? bounds.midY : 112))
    if !picks.isEmpty {
      let g = NSAttributedString(string: "Click or ← → to choose   ·   return copies   ·   delete removes   ·   esc goes back",
                                 attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor(white: 0.45, alpha: 1)])
      g.draw(at: NSPoint(x: bounds.midX - g.size().width / 2, y: 84))
    }
  }
  override func mouseDown(with e: NSEvent) {
    let pt = convert(e.locationInWindow, from: nil), n = min(picks.count, DECK_N), cw: CGFloat = 200, gap: CGFloat = 28
    let x0 = bounds.midX - (CGFloat(n) * (cw + gap) - gap) / 2, i = Int(floor((pt.x - x0) / (cw + gap)))
    guard i >= 0, i < n, pt.x - x0 - CGFloat(i) * (cw + gap) <= cw, abs(pt.y - bounds.midY) < 170 else { return }
    sel = i; needsDisplay = true
    if e.clickCount == 2 { deckCopy() }
  }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

// "How it works": a thin line from the notch to the sensor's live readings, then three tiles showing the path of the
// light: white light from the screen, the color that bounces back (your last one), and what the sensor read.
var lastBounce: V3? = nil
final class HowView: NSView {
  let live = NSTextField(labelWithString: ""), colorTile = NSView(), readTile = NSTextField(labelWithString: "")
  init(frame: NSRect, notchDepth: CGFloat) {
    super.init(frame: frame)
    wantsLayer = true; layer?.backgroundColor = NSColor.white.cgColor
    let W = frame.width, H = frame.height, ink = NSColor(white: 0.07, alpha: 1), soft = NSColor(white: 0.46, alpha: 1)
    func y(_ top: CGFloat, _ h: CGFloat) -> CGFloat { H - (H / 2 + top - 491) - h }    // laid out for a screen 982 points tall, kept centered
    func label(_ s: String, _ f: NSFont, _ c: NSColor, _ r: NSRect, _ align: NSTextAlignment = .left, kern: CGFloat = 0, lh: CGFloat = 1) -> NSTextField {
      let p = NSMutableParagraphStyle(); p.alignment = align; p.lineHeightMultiple = lh
      let t = NSTextField(labelWithString: ""); t.maximumNumberOfLines = 0; t.lineBreakMode = .byWordWrapping
      t.attributedStringValue = NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: c, .kern: kern, .paragraphStyle: p])
      t.frame = r; addSubview(t); return t
    }
    // the label, hanging from the notch
    let top = H - max(notchDepth, 24)
    let line = NSView(frame: NSRect(x: W / 2 - 0.5, y: top - 64, width: 1, height: 56)); line.wantsLayer = true
    line.layer?.backgroundColor = NSColor(white: 0, alpha: 0.28).cgColor; addSubview(line)
    _ = label("Light sensor, beside the camera", .systemFont(ofSize: 13, weight: .medium), ink, NSRect(x: 0, y: top - 92, width: W, height: 18), .center)
    live.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular); live.textColor = soft; live.alignment = .center
    live.frame = NSRect(x: 0, y: top - 112, width: W, height: 16); addSubview(live)
    // the title and the three tiles
    _ = label("How it sees color", .systemFont(ofSize: 30, weight: .semibold), ink, NSRect(x: 0, y: y(262, 38), width: W, height: 38), .center, kern: -0.5)
    let T: CGFloat = 192, gap: CGFloat = 64, x0 = W / 2 - (3 * T + 2 * gap) / 2, ty = y(340, T)
    let caps = ["The screen shines white light on it.", "It bounces back its own color.", "The sensor beside the camera reads that light."]
    for i in 0..<3 {
      let x = x0 + CGFloat(i) * (T + gap)
      let tile = i == 1 ? colorTile : NSView()
      tile.frame = NSRect(x: x, y: ty, width: T, height: T); tile.wantsLayer = true
      let l = tile.layer!; l.cornerRadius = 18; l.masksToBounds = false
      switch i {
      case 0:  // white light: a warm glow around a white tile
        l.backgroundColor = NSColor.white.cgColor; l.borderWidth = 1; l.borderColor = NSColor(white: 0, alpha: 0.08).cgColor
        l.shadowColor = NSColor(srgbRed: 1, green: 0.93, blue: 0.78, alpha: 1).cgColor; l.shadowOpacity = 1; l.shadowRadius = 34; l.shadowOffset = .zero
      case 1:
        l.shadowOpacity = 0.28; l.shadowRadius = 22; l.shadowOffset = CGSize(width: 0, height: -14)
      default:
        l.backgroundColor = NSColor(white: 0.957, alpha: 1).cgColor
      }
      addSubview(tile)
      _ = label(String(format: "%02d", i + 1), .monospacedDigitSystemFont(ofSize: 12, weight: .medium), NSColor(white: 0.54, alpha: 1),
                NSRect(x: x, y: ty - 40, width: T, height: 16))
      _ = label(caps[i], .systemFont(ofSize: 15), ink, NSRect(x: x, y: ty - 92, width: T, height: 44), lh: 1.15)
      if i < 2 { _ = label("→", .systemFont(ofSize: 18, weight: .light), NSColor(white: 0.62, alpha: 1), NSRect(x: x + T, y: ty + T / 2 - 12, width: gap, height: 24), .center) }
    }
    readTile.font = .monospacedDigitSystemFont(ofSize: 17, weight: .medium); readTile.textColor = NSColor(white: 0.2, alpha: 1)
    readTile.maximumNumberOfLines = 3; readTile.frame = NSRect(x: x0 + 2 * (T + gap) + 26, y: ty + T / 2 - 44, width: T - 40, height: 88); addSubview(readTile)
    _ = label("The screen blinks black once to measure the room's own light, which is then subtracted. It's the sensor macOS uses for True Tone. The camera stays off.",
              .systemFont(ofSize: 14), soft, NSRect(x: W / 2 - 260, y: y(690, 44), width: 520, height: 44), .center, lh: 1.25)
    // the way back: a pill-shaped button right under the text
    let back = NSMutableAttributedString(string: "esc   ", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold), .foregroundColor: ink])
    back.append(NSAttributedString(string: "Back to measuring", attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: ink]))
    let b = KeyButton(title: "", target: nil, action: nil)
    b.isBordered = false; b.refusesFirstResponder = true; b.attributedTitle = back
    b.target = b; b.action = #selector(KeyButton.go); b.run = { toggleHow() }
    let bw = b.fittingSize.width + 44
    b.frame = NSRect(x: W / 2 - bw / 2, y: y(770, 40), width: bw, height: 40)
    b.wantsLayer = true; b.layer?.cornerRadius = 20; b.layer?.borderWidth = 1
    b.layer?.borderColor = NSColor(white: 0, alpha: 0.16).cgColor; b.layer?.backgroundColor = NSColor(white: 0.97, alpha: 1).cgColor
    addSubview(b)
  }
  required init?(coder: NSCoder) { fatalError() }
  // before it opens: your last color and what the sensor read for it (a red hat's numbers until you've measured one)
  func refresh() {
    let c = picks.last?.c ?? (0.867, 0.239, 0.302), r = lastBounce ?? (57.2, 33.0, 13.2)
    colorTile.layer?.backgroundColor = ns(c).cgColor; colorTile.layer?.shadowColor = ns(c).cgColor
    let p = NSMutableParagraphStyle(); p.lineHeightMultiple = 1.5
    readTile.attributedStringValue = NSAttributedString(string: String(format: "X   %.1f\nY   %.1f\nZ   %.1f", r.0, r.1, r.2),
      attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .medium), .foregroundColor: NSColor(white: 0.2, alpha: 1), .paragraphStyle: p])
  }
  // the live line: what the sensor reads right now, and the color temperature of the room's light
  func update(_ v: V3) {
    let sum = v.0 + v.1 + v.2
    var k = ""
    if sum > 0.5 {
      let x: Double = v.0 / sum, y: Double = v.1 / sum
      let n: Double = (x - 0.3320) / (0.1858 - y)
      let cct: Double = ((449.0 * n + 3525.0) * n + 6823.3) * n + 5520.33     // McCamy's formula
      k = String(format: "   ·   %.0f K", cct)
    }
    live.stringValue = String(format: "X %.1f   Y %.1f   Z %.1f", v.0, v.1, v.2) + k
  }
  override func mouseDown(with e: NSEvent) { toggleHow() }
}

// The room's light, in the window: the same reading as `holdhue light`. The page is dark so the screen's own light
// doesn't count, and the orb is lit with the room light's own tint.
final class RoomView: NSView {
  let orb = NSView(), kText = NSTextField(labelWithString: ""), kName = NSTextField(labelWithString: ""), luxText = NSTextField(labelWithString: "")
  let bar = CAGradientLayer(), marker = NSView()
  // the scale from warm to cool: roughly what a light of each temperature looks like
  static let STOPS: [(Double, Int)] = [(2000, 0xFF8912), (3000, 0xFFB46B), (4000, 0xFFD1A3), (5000, 0xFFE4CE), (6500, 0xFFF9FD), (8000, 0xE3E9FF)]
  static func pos(_ k: Double) -> Double { max(0, min(1, (k - 2000) / 6000)) }
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true; layer?.backgroundColor = NSColor(white: 0.05, alpha: 1).cgColor
    let W = frame.width, cy = frame.height / 2
    func put(_ t: NSTextField, _ size: CGFloat, _ w: NSFont.Weight, _ a: CGFloat, _ r: NSRect, _ align: NSTextAlignment = .center) {
      t.font = .systemFont(ofSize: size, weight: w); t.textColor = NSColor(white: 1, alpha: a); t.alignment = align; t.frame = r; addSubview(t)
    }
    orb.frame = NSRect(x: W / 2 - 80, y: cy + 100, width: 160, height: 160); orb.wantsLayer = true
    orb.layer!.cornerRadius = 80; orb.layer!.shadowOpacity = 0.6; orb.layer!.shadowRadius = 60; orb.layer!.shadowOffset = .zero
    addSubview(orb)
    put(kText, 64, .semibold, 1, NSRect(x: 0, y: cy, width: W, height: 78))
    put(kName, 20, .regular, 0.62, NSRect(x: 0, y: cy - 36, width: W, height: 28))
    let BW: CGFloat = 420, bx = W / 2 - BW / 2, by = cy - 84
    bar.frame = CGRect(x: bx, y: by, width: BW, height: 6); bar.cornerRadius = 3
    bar.startPoint = CGPoint(x: 0, y: 0.5); bar.endPoint = CGPoint(x: 1, y: 0.5)
    bar.colors = Self.STOPS.map { ns(fromHex($0.1)).cgColor }; bar.locations = Self.STOPS.map { NSNumber(value: Self.pos($0.0)) }
    layer!.addSublayer(bar)
    marker.frame = NSRect(x: bx, y: by - 6, width: 3, height: 18); marker.wantsLayer = true
    marker.layer!.backgroundColor = NSColor.white.cgColor; marker.layer!.cornerRadius = 1.5; addSubview(marker)
    put(NSTextField(labelWithString: "warm  2000 K"), 12, .medium, 0.45, NSRect(x: bx, y: by - 28, width: 200, height: 16), .left)
    put(NSTextField(labelWithString: "8000 K  cool"), 12, .medium, 0.45, NSRect(x: bx + BW - 200, y: by - 28, width: 200, height: 16), .right)
    put(luxText, 17, .medium, 0.85, NSRect(x: 0, y: by - 84, width: W, height: 24))
    let note = NSTextField(labelWithString: "The screen goes dark so its own light doesn't count. Read by the sensor beside the camera; the camera stays off.")
    put(note, 13, .regular, 0.45, NSRect(x: 0, y: by - 118, width: W, height: 20))
    let back = NSMutableAttributedString(string: "esc   ", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white])
    back.append(NSAttributedString(string: "Back to measuring", attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: NSColor.white]))
    let b = KeyButton(title: "", target: nil, action: nil)
    b.isBordered = false; b.refusesFirstResponder = true; b.attributedTitle = back
    b.target = b; b.action = #selector(KeyButton.go); b.run = { toggleRoom() }
    let bw = b.fittingSize.width + 44
    b.frame = NSRect(x: W / 2 - bw / 2, y: by - 186, width: bw, height: 40)
    b.wantsLayer = true; b.layer?.cornerRadius = 20; b.layer?.borderWidth = 1
    b.layer?.borderColor = NSColor(white: 1, alpha: 0.22).cgColor; b.layer?.backgroundColor = NSColor(white: 1, alpha: 0.06).cgColor
    addSubview(b)
  }
  required init?(coder: NSCoder) { fatalError() }
  func update() {
    let (lux, k, c) = readRoom(), dark = lux < 1 || c.1 <= 0
    orb.isHidden = dark; marker.isHidden = dark
    kText.stringValue = dark ? "Too dark" : String(format: "%.0f K", (k / 50).rounded() * 50)
    kName.stringValue = dark ? "to read the light's color" : tempName(k)
    luxText.stringValue = String(format: "%.0f lux   ·   ", lux) + roomName(lux)
    guard !dark else { return }
    let t = ns(tint(c)).cgColor; orb.layer!.backgroundColor = t; orb.layer!.shadowColor = t
    marker.frame.origin.x = bar.frame.minX + CGFloat(Self.pos(k)) * bar.frame.width - 1.5
  }
}

// MARK: the window
final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }
let app = NSApplication.shared
app.setActivationPolicy(.regular)
// the MacBook's own screen, where the sensor is (an external display can't light the object)
func isBuiltIn(_ s: NSScreen) -> Bool {
  (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDisplayIsBuiltin($0.uint32Value) != 0 } ?? false
}
guard let screen = NSScreen.screens.first(where: isBuiltIn) else {
  fail("holdhue needs the MacBook's own screen", ["It reads the light sensor next to the camera.", "Open the lid and run it again."], code: 1)
}
let W = screen.frame.width, H = screen.frame.height
DECK_N = max(1, min(7, Int(W - 68) / 228))
// Everything it says while you hold something up sits in the lower half, since the top is covered by what you hold.
let promptY = round(H * 0.36)
let win = KeyWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
win.backgroundColor = .white; win.collectionBehavior = [.fullScreenPrimary]
let root = NSView(frame: NSRect(x: 0, y: 0, width: W, height: H)); win.contentView = root
let light = LightView(frame: root.bounds); root.addSubview(light)
let prompt = label(24, .medium), copied = label(14, .medium), name = label(56, .semibold), meta = label(15, mono: true)
let sensorL = label(11, mono: true), brand = NSImageView(frame: NSRect(x: 56, y: 34, width: 24, height: 24))
prompt.alignment = .center; copied.alignment = .center; sensorL.alignment = .right
prompt.frame = NSRect(x: 0, y: promptY, width: W, height: 58)
let pill = NSView(frame: NSRect(x: W / 2 - 52, y: promptY + 96, width: 104, height: 30))
pill.wantsLayer = true; pill.layer?.cornerRadius = 15; pill.alphaValue = 0
copied.frame = NSRect(x: 0, y: 6, width: 104, height: 18); copied.alphaValue = 1
pill.addSubview(copied)
name.frame = NSRect(x: 53, y: 104 + 28, width: W * 0.6, height: 68)
meta.frame = NSRect(x: 56, y: 104, width: W / 2, height: 22)
sensorL.frame = NSRect(x: W / 2, y: 66, width: W / 2 - 40, height: 16)   // above the row of keys, so they never overlap
brand.image = logoBlack; brand.imageScaling = .scaleProportionallyUpOrDown
for v in [prompt, pill, name, meta, sensorL] as [NSView] { root.addSubview(v) }
root.addSubview(brand)
let sub = label(15), arrow = label(22, .light)
sub.alignment = .center; sub.frame = NSRect(x: W / 2 - 340, y: promptY - 88, width: 680, height: 84)
sub.maximumNumberOfLines = 3; sub.lineBreakMode = .byWordWrapping
arrow.alignment = .center; arrow.stringValue = "↑"; arrow.frame = NSRect(x: 0, y: promptY + 62, width: W, height: 28)
root.addSubview(sub); root.addSubview(arrow)
// the keys along the bottom; each one is also a button
final class KeyButton: NSButton {
  var run: () -> Void = {}
  @objc func go() { run() }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
let hintBar = NSStackView(); hintBar.orientation = .horizontal; hintBar.spacing = 22; hintBar.alphaValue = 0
var hintButtons: [(KeyButton, String, String)] = []
func addHint(_ key: String, _ what: String, _ run: @escaping () -> Void) {
  let b = KeyButton(title: "", target: nil, action: nil)
  b.isBordered = false; b.refusesFirstResponder = true; b.target = b; b.action = #selector(KeyButton.go)
  b.run = { if hintBar.alphaValue > 0.5 { run() } }     // hidden while measuring, so a click there does nothing
  hintBar.addArrangedSubview(b); hintButtons.append((b, key, what))
}
func paintHints(_ ink: NSColor) {
  for (b, key, what) in hintButtons {
    let a = NSMutableAttributedString(string: key + "  ", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: ink])
    a.append(NSAttributedString(string: what, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: ink.withAlphaComponent(0.75)]))
    b.attributedTitle = a
  }
}
root.addSubview(hintBar)
// the logo opens the GitHub repo (a transparent button over it)
let logoLink = KeyButton(title: "", target: nil, action: nil)
logoLink.isBordered = false; logoLink.isTransparent = true; logoLink.refusesFirstResponder = true
logoLink.target = logoLink; logoLink.action = #selector(KeyButton.go); logoLink.frame = brand.frame.insetBy(dx: -6, dy: -6)
logoLink.run = { if brand.alphaValue > 0.5 { NSWorkspace.shared.open(URL(string: "https://github.com/Rishikhesh/holdhue")!) } }
root.addSubview(logoLink)
// "rishikhesh/holdhue" beside the logo; a click opens the page
let site = KeyButton(title: "", target: nil, action: nil)
site.isBordered = false; site.refusesFirstResponder = true; site.target = site; site.action = #selector(KeyButton.go)
site.run = { if site.alphaValue > 0.5 { NSWorkspace.shared.open(URL(string: "https://github.com/Rishikhesh/holdhue")!) } }
site.alphaValue = 0; root.addSubview(site)
func paintSite(_ ink: NSColor) {
  let t = NSMutableAttributedString(string: "rishikhesh/", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .regular), .foregroundColor: ink.withAlphaComponent(0.55)])
  t.append(NSAttributedString(string: "holdhue", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: ink]))
  site.attributedTitle = t
  site.frame = NSRect(x: 56 + 24 + 12, y: 36, width: site.fittingSize.width, height: 20); layoutHints()
}
// centered, unless that would run into the logo on a narrow screen (or one set to larger text)
func layoutHints() {
  let w = hintBar.fittingSize.width
  hintBar.frame = NSRect(x: max(W / 2 - w / 2, site.frame.maxX + 28), y: 30, width: w, height: 24)
}
// Progress while you hold it up: one long line just under the word, from the moment it finds something to the
// color. It stays on screen through the black blink, since the sensor only sees the light at the top. Its label is
// used only by the brightness meter.
let PW = round(min(560, W * 0.4))
let progWrap = NSView(frame: NSRect(x: W / 2 - PW / 2, y: promptY - 40, width: PW, height: 44)); progWrap.alphaValue = 0
let progLabel = label(14, .medium); progLabel.alphaValue = 1; progLabel.alignment = .center
progLabel.textColor = NSColor(white: 0.5, alpha: 1); progLabel.frame = NSRect(x: 0, y: 14, width: PW, height: 20)
progWrap.wantsLayer = true; progWrap.addSubview(progLabel)
let track = CALayer(), fill = CALayer()
track.frame = CGRect(x: 0, y: 0, width: PW, height: 4); track.cornerRadius = 2; track.backgroundColor = NSColor(white: 0.5, alpha: 0.28).cgColor
fill.frame = CGRect(x: 0, y: 0, width: 0, height: 4); fill.cornerRadius = 2; fill.backgroundColor = NSColor(white: 0.5, alpha: 1).cgColor
progWrap.layer?.addSublayer(track); progWrap.layer?.addSublayer(fill)
root.addSubview(progWrap)
// right under the word while measuring; under the two lines of explanation for the brightness meter
func placeProgress(underSub: Bool) { progWrap.setFrameOrigin(NSPoint(x: W / 2 - PW / 2, y: underSub ? promptY - 150 : promptY - 40)) }
func tintProgress(_ c: NSColor) {
  progLabel.textColor = c; fill.backgroundColor = c.cgColor; track.backgroundColor = c.withAlphaComponent(0.25).cgColor
}
func progress(_ f: Double, _ text: String) {
  CATransaction.begin(); CATransaction.setDisableActions(true)
  fill.frame = CGRect(x: 0, y: 0, width: PW * max(0, min(1, f)), height: 4)
  CATransaction.commit()
  if progLabel.stringValue != text { progLabel.stringValue = text }
}
let deck = DeckView(frame: root.bounds); deck.isHidden = true; root.addSubview(deck)
let how = HowView(frame: root.bounds, notchDepth: screen.safeAreaInsets.top); how.isHidden = true; root.addSubview(how)
let roomView = RoomView(frame: root.bounds); roomView.isHidden = true; root.addSubview(roomView)
func overlayOpen() -> Bool { !deck.isHidden || !how.isHidden || !roomView.isHidden }
win.setFrame(screen.frame, display: true)
win.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
app.presentationOptions = [.hideDock, .hideMenuBar]
NSCursor.setHiddenUntilMouseMoves(true)

func fade(_ v: NSView, _ a: CGFloat, _ d: Double = 0.45) { NSAnimationContext.runAnimationGroup { c in c.duration = d; v.animator().alphaValue = a } }

// MARK: sound: short tones generated here rather than loaded from files (mallet notes, a rising chord, a drop). M turns them off.
final class Sfx {
  let engine = AVAudioEngine(), fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
  var players: [AVAudioPlayerNode] = [], riser = AVAudioPlayerNode(), next = 0, buf: [String: AVAudioPCMBuffer] = [:], on = true
  init() {
    for p in (0..<5).map({ _ in AVAudioPlayerNode() }) + [riser] { engine.attach(p); engine.connect(p, to: engine.mainMixerNode, format: fmt); if p !== riser { players.append(p) } }
    engine.mainMixerNode.outputVolume = 0.7
  }
  func start() { if (try? engine.start()) != nil { (players + [riser]).forEach { $0.play() } } }
  func make(_ name: String, _ dur: Double, _ f: (Double) -> Double) {
    let n = AVAudioFrameCount(dur * 48_000), b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!
    b.frameLength = n
    for i in 0..<Int(n) { let v = Float(f(Double(i) / 48_000)); b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v }
    buf[name] = b
  }
  func play(_ name: String) {
    guard on, engine.isRunning, let b = buf[name] else { return }
    let p = players[next]; next = (next + 1) % players.count
    p.scheduleBuffer(b, at: nil, options: .interrupts)
  }
  func rise() { guard on, engine.isRunning, let b = buf["rise"] else { return }; riser.scheduleBuffer(b, at: nil, options: .interrupts); riser.volume = 1 }
  func stopRise() { riser.stop(); riser.play() }
}
let sfx = Sfx()
// a mallet: a soft attack and the partials of a wooden bar (1 : 3.93 : 9.2), each dying away faster than the last
func mallet(_ t: Double, _ f: Double, _ d: Double) -> Double {
  guard t >= 0 else { return 0 }
  let p1 = sin(2 * .pi * f * t) * exp(-t / d)
  let p2 = 0.32 * sin(2 * .pi * f * 3.93 * t) * exp(-t / (d * 0.35))
  let p3 = 0.08 * sin(2 * .pi * f * 9.2 * t) * exp(-t / (d * 0.12))
  return min(1, t / 0.003) * (p1 + p2 + p3)
}
sfx.make("tick", 0.08) { 0.09 * mallet($0, 2_637, 0.02) }                                          // a key, a step
sfx.make("lock", 0.5) { 0.2 * (mallet($0, 1_318.5, 0.12) + 0.8 * mallet($0 - 0.06, 1_975.5, 0.14)) } // it found something
sfx.make("blink", 0.3) { t in                                                                      // the black blink:
  let phase: Double = 2 * Double.pi * (170 * t - 300 * t * t)                                      // a low thump, falling
  return 0.4 * sin(phase) * exp(-t / 0.06) * min(1, t / 0.004)
}
sfx.make("rise", 2.0) { t in                                                                       // the measurement:
  let g = pow(2, t / 1.9), env = min(1, t / 0.35) * max(0, min(1, (1.95 - t) / 0.15))              // a chord rising an octave
  let trem = 1 + 0.12 * sin(2 * .pi * 5 * t), k = 2 * Double.pi * 220 * (1.9 / log(2)) * (g - 1)
  return 0.035 * env * trem * (sin(k) + 0.5 * sin(1.5 * k) + 0.35 * sin(2 * k))
}
sfx.make("done", 1.6) { t in                                                                       // got it: four notes up
  let notes: [(Double, Double)] = [(1_046.5, 0), (1_318.5, 0.07), (1_568, 0.14), (2_093, 0.21)]
  var v = 0.0
  for (f, o) in notes { v += 0.17 * mallet(t - o, f, 0.45) }
  let after = max(0, t - 0.2), swell = min(1, after / 0.15) * exp(-after / 0.7)                   // and a soft chord under them
  for (f, _) in notes.prefix(3) { v += 0.018 * swell * sin(2 * .pi * f * t) }
  return v
}
sfx.make("pop", 0.12) { t in                                                                       // copied: a water drop
  let phase: Double = 2 * Double.pi * (600 * t + 8_000 * t * t)
  return 0.17 * sin(phase) * exp(-t / 0.03) * min(1, t / 0.002)
}
sfx.make("fail", 0.6) { 0.16 * (mallet($0, 880, 0.15) + mallet($0 - 0.12, 698.5, 0.2)) }          // try again: two notes down
sfx.start()
// headphones plugged in or unplugged: the engine stops, so start it again
NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: sfx.engine, queue: .main) { _ in sfx.start() }
func haptic(_ p: NSHapticFeedbackManager.FeedbackPattern) { NSHapticFeedbackManager.defaultPerformer.perform(p, performanceTime: .now) }

// MARK: the motion sensor (pauses while the Mac is being moved; read-only, no admin password)
var acc: V3 = (0, 0, 0), accSlow: V3 = (0, 0, 0), accSeen = false, lastMove = Date.distantPast, accEnergy = 0.0
do {
  var it: io_iterator_t = 0
  IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDriver"), &it)
  while case let svc = IOIteratorNext(it), svc != 0 {
    for (k, v) in [("SensorPropertyReportingState", 1), ("SensorPropertyPowerState", 1), ("ReportInterval", 10_000)] {
      IORegistryEntrySetCFProperty(svc, k as CFString, v as CFNumber)
    }
    IOObjectRelease(svc)
  }
}
let hid = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(hid, [kIOHIDPrimaryUsagePageKey: 0xFF00, kIOHIDPrimaryUsageKey: 3] as CFDictionary)
IOHIDManagerRegisterInputReportCallback(hid, { _, _, _, _, _, report, len in
  guard len >= 18 else { return }
  func i32(_ o: Int) -> Double { var v: Int32 = 0; memcpy(&v, report + o, 4); return Double(Int32(littleEndian: v)) / 65536.0 }
  acc = (i32(6), i32(10), i32(14))
  if !accSeen { accSlow = acc; accSeen = true }
}, nil)
IOHIDManagerScheduleWithRunLoop(hid, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
IOHIDManagerOpen(hid, IOOptionBits(kIOHIDOptionsTypeNone))
// Moving: sustained motion, not a single bump.
func moving(_ now: Date) -> Bool {
  guard accSeen else { return false }
  accSlow = (accSlow.0 + 0.02 * (acc.0 - accSlow.0), accSlow.1 + 0.02 * (acc.1 - accSlow.1), accSlow.2 + 0.02 * (acc.2 - accSlow.2))
  let dx = acc.0 - accSlow.0, dy = acc.1 - accSlow.1, dz = acc.2 - accSlow.2
  // Pressing something against the screen, a wobbly table or typing gives short jolts that fade within a fraction
  // of a second, while carrying or tilting the Mac keeps going. So this follows a smoothed level of motion (over
  // about a quarter second) with each jolt capped, and only sustained motion counts. Small shifts during a scan
  // are caught anyway by comparing its two white readings.
  let d = min((dx * dx + dy * dy + dz * dz).squareRoot(), 0.3)
  accEnergy += 0.06 * (d - accEnergy)
  if accEnergy > 0.05 { lastMove = now }
  return now.timeIntervalSince(lastMove) < 0.6
}

// MARK: how bright the screen is
// The brightness setting (0 to 1, the one the brightness keys and auto-brightness change), read through
// DisplayServices, the private framework the brightness keys use. Below half, the screen can't reach its cap even at
// its HDR maximum (at 22%, a red hat read 30 times dimmer than at 100%), so holdhue asks for at least half.
typealias GetBrightness = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
let getBrightness: GetBrightness? = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
  .flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: GetBrightness.self) }
let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
func brightnessSetting() -> Double? {
  guard let f = getBrightness else { return nil }
  var b: Float = 0
  return f(displayID, &b) == 0 ? Double(b) : nil
}
var setting = -1.0, dimBlocked = false, brightNow = -1.0, lastBrightCheck = Date.distantPast

// MARK: the sequence
// The steps: watching → hold (something is close and still) → scan (bright white, one black blink, white again)
// → pour (the color fills the screen) → watching again, over the new color.
//
// How it knows something is there. `room` is what the sensor reads with nothing close. It's learned only while nothing
// is close and kept until the screen or the room changes.
//
// In a dim room the screen is the main light, so a thing held to the glass reads well above the room: the screen's
// light bounces back off it. "There" is far above the room and "gone" is back near it, with a gap between the two
// lines, so a reading that wobbles near one of them can't flip back and forth. A reading that falls is the room
// getting darker (or the screen, once a color fills it), so the room level follows it down.
//
// In a lit room the room's light is most of the reading. A thing pressed flat blocks that light and bounces back
// the screen's, and the two can come out about even, so the level alone can miss it. Two more signs are used there:
//   - a deep fall below the room (something covering the sensor), and
//   - a probe: every 1.3 seconds the glow brightens for a moment. Room light doesn't change with the glow, but light
//     bounced off something against the glass does. If the reading rises with the glow, something is there.
//
// After a measurement it waits for the thing to be taken away before it will measure again.
enum S { case watching, hold, scan, pour }
enum Lock { case rise, cover, probe }              // how it knew something was there
var state = S.watching, t0 = Date(), near = 0, settingWhite = false, measureNow = false, lockKind = Lock.rise, byKey = false
var bg: V3 = (1, 1, 1), chip: V3? = nil, newC: V3 = (1, 1, 1), prox = 0.0, lastSensorText = Date.distantPast
var recent: [Double] = [], samples: [[V3]] = [[], [], []], scanPeak = 1.0, edr = 1.0, live: V3 = (0, 0, 0)
var room = -1.0, armed = true, awayFrames = 0, fails = 0, liftHintAt = Date.distantFuture, lastCancel = Date.distantPast
var cooldownUntil = Date().addingTimeInterval(0.6), msgUntil: Date? = nil, wasMoving = false, sensorMissing = 0
let LIT = 25.0                                     // a room this bright (with the white page) counts as lit
func lit() -> Bool { room >= LIT }
func presentLine() -> Double { max(room * 1.8, room + 10) }
func awayLine() -> Double { max(room * 1.35, room + 5) }
func coverLine() -> Double { lit() ? room * 0.45 : -1 }

// The probe (lit rooms only) compares the reading just before the glow brightens with the reading at its peak. What
// a probe adds with nothing there (the glow's own light reaching the sensor) is learned as it goes: it's taken as
// the second smallest of the last eight. Until a scan has confirmed one, it's assumed to be at most 10%.
let PROBE = 0.6
var probeAt = Date(), probePre: [Double] = [], probeTop: [Double] = [], probeDeltas: [Double] = []
var probeCalibrated = false, probeLast = 0.0, probeBase = 0.0, probeStrong = false
var hits = 0, nopes = 0, lastProbe: Bool? = nil, probeSaysThere = false
func probing() -> Bool { state == .watching && lit() && !overlayOpen() && !dimBlocked }
func probeLevel(_ now: Date) -> Double {           // 0 to 1: how bright the probe has made the glow right now
  guard probing() else { return 0 }
  let x = now.timeIntervalSince(probeAt)
  guard x >= 0, x <= PROBE else { return 0 }
  let s = sin(.pi * x / PROBE); return s * s
}
func inProbe(_ now: Date) -> Bool { let x = now.timeIntervalSince(probeAt); return x >= -0.02 && x < PROBE + 0.3 }
func resetProbe(_ at: Date) { probeAt = at; probePre = []; probeTop = []; hits = 0; nopes = 0; lastProbe = nil; probeSaysThere = false }
// called every frame while probing; returns whether something is there when a probe ends
func probe(_ now: Date, _ y: Double) -> Bool? {
  let x = now.timeIntervalSince(probeAt)
  if x >= -0.2 && x < 0 { probePre.append(y) }
  else if x >= 0.22 && x < 0.4 { probeTop.append(y) }
  else if x >= PROBE + 0.1 {
    probeAt = now.addingTimeInterval(0.6)
    defer { probePre = []; probeTop = [] }
    guard probePre.count >= 6, probeTop.count >= 6 else { return nil }
    let b = probePre.reduce(0, +) / Double(probePre.count), t = probeTop.reduce(0, +) / Double(probeTop.count)
    let d = max(0, t - b)
    probeBase = b; probeLast = d; probeDeltas = Array((probeDeltas + [d]).suffix(8))
    let pool = (probeDeltas + (probeCalibrated ? [] : [0.1 * b])).sorted()
    let empty = pool.count >= 3 ? pool[1] : pool[0]
    probeStrong = d > empty * 3 + max(6, 0.15 * b)
    return d > empty * 2 + max(4, 0.12 * b)
  }
  return nil
}
// the scan's three steps: white (rising from the page's white), black (the blink), then white again. The last
// TAIL seconds of each step are read.
var STEPS: [Double] = [0.55, 0.45, 0.45], RAMP = 0.12, TAIL = 0.2, POUR = 1.25, HOLD = 0.45
var TOTAL: Double { HOLD + STEPS.reduce(0, +) }     // about two seconds from "Hold still" to the color
var hintNow = ""
func ease(_ x: Double) -> Double { let c = max(0, min(1, x)); return c * c * (3 - 2 * c) }
func linV(_ c: V3) -> V3 { (lin(c.0), lin(c.1), lin(c.2)) }
let PROMPT = "Hold something against the top of the screen", SUB = "Press it flat on the glass, right where it glows.\nThe screen blinks once, then shows its color."
func inkNow(gray: Bool = false) -> NSColor {
  if let c = chip { return ns(ink(c), gray ? 0.82 : 1) }
  return NSColor(white: gray ? 0.36 : 0.07, alpha: 1)
}
// the prompt: one large centered line, with up to three lines of plain instructions under it in dark gray
func say(_ s: String, gray: Bool = false, sub subText: String = "") {
  let center = NSMutableParagraphStyle(); center.alignment = .center
  prompt.attributedStringValue = NSAttributedString(string: s, attributes: [
    .font: NSFont.systemFont(ofSize: 46, weight: .semibold), .kern: -1.3, .foregroundColor: inkNow(gray: gray), .paragraphStyle: center])
  fade(prompt, 1)
  let lines = NSMutableParagraphStyle(); lines.alignment = .center; lines.lineHeightMultiple = 1.3
  let subInk: NSColor = chip.map { ns(ink($0), 0.82) } ?? NSColor(white: 0.27, alpha: 1)
  sub.attributedStringValue = NSAttributedString(string: subText, attributes: [
    .font: NSFont.systemFont(ofSize: 18), .foregroundColor: subInk, .paragraphStyle: lines])
  fade(sub, subText.isEmpty ? 0 : 1)
}
func scanWord(_ s: String, onBlack: Bool) {
  let center = NSMutableParagraphStyle(); center.alignment = .center
  prompt.attributedStringValue = NSAttributedString(string: s, attributes: [
    .font: NSFont.systemFont(ofSize: 46, weight: .semibold), .kern: -1.3,
    .foregroundColor: NSColor(white: onBlack ? 0.42 : 0.3, alpha: 1), .paragraphStyle: center])
  prompt.alphaValue = 1
}
func sayIdle() {
  if chip == nil { say(PROMPT, sub: SUB); fade(arrow, 1) }
  else { say("Hold up the next thing", gray: true); fade(arrow, 0) }
}
// the corner pieces and the keys take the chip's text color, or gray on the white page
func paintChrome() {
  let k: NSColor = chip.map { ns(ink($0)) } ?? NSColor(white: 0.07, alpha: 1)
  paintHints(chip == nil ? NSColor(white: 0.2, alpha: 1) : k); layoutHints()
  paintSite(chip == nil ? NSColor(white: 0.12, alpha: 1) : k)
  sensorL.textColor = chip == nil ? NSColor(white: 0.45, alpha: 1) : k.withAlphaComponent(0.72)
  brand.image = chip.map { logo(hexOf(ink($0))) ?? logoBlack } ?? logoBlack
  arrow.textColor = chip == nil ? NSColor(white: 0.07, alpha: 0.5) : k.withAlphaComponent(0.7)
  tintProgress(chip == nil ? NSColor(white: 0.46, alpha: 1) : k)
}
func chrome(_ on: Bool, _ d: Double = 0.45) { for v in [brand, site, sensorL, hintBar] as [NSView] { fade(v, on ? 1 : 0, d) } }

func showLabels(_ on: Bool) { for v in [name, meta] as [NSView] { fade(v, on && chip != nil ? 1 : 0, 0.3) } }
func note(_ s: String, sub subText: String = "", for secs: Double = 3) { say(s, gray: false, sub: subText); fade(arrow, 0); msgUntil = Date().addingTimeInterval(secs) }
func backToWatching(cool: Double) {
  state = .watching; near = 0; bg = chip ?? (1, 1, 1); recent = []; measureNow = false
  cooldownUntil = Date().addingTimeInterval(cool)
  chrome(true); showLabels(true); fade(progWrap, 0, 0.25); hintNow = ""; paintChrome(); sfx.stopRise()
  resetProbe(Date().addingTimeInterval(cool + 0.3))
}
var lastStep = -1
func startScan() {
  state = .scan; t0 = Date(); samples = [[], [], []]; lastStep = -1
  for v in [sub, arrow, pill, name, meta, sensorL, brand, site, hintBar] as [NSView] { v.alphaValue = 0 }
  scanWord("Lighting it", onBlack: false)
  // light the object with everything the screen can give: it asks for more than any screen can show (see `ref`)
  edr = max(1, Double(screen.maximumExtendedDynamicRangeColorComponentValue)); scanPeak = 16
  setting = brightnessSetting() ?? -1
  tintProgress(NSColor(white: 0.5, alpha: 1))       // reads on both the white and the black
}
// a small pill for short messages, tinted faintly with its own text color so it sits lightly on the color under it
var flashID = 0
func flash(_ text: String, on under: V3? = nil, sound: String = "pop") {
  let c = under ?? chip ?? (1, 1, 1), k = ink(c)
  copied.textColor = ns(k); copied.stringValue = text; copied.alignment = .center
  let tw = ceil(copied.attributedStringValue.size().width) + 34
  pill.frame = NSRect(x: W / 2 - tw / 2, y: promptY + 96, width: tw, height: 30); copied.frame = NSRect(x: 0, y: 6, width: tw, height: 18)
  pill.layer?.backgroundColor = ns(k, isLight(c) ? 0.08 : 0.18).cgColor
  pill.layer?.borderColor = ns(k, isLight(c) ? 0.14 : 0.24).cgColor; pill.layer?.borderWidth = 1
  root.addSubview(pill, positioned: .above, relativeTo: nil)
  fade(pill, 1, 0.25); sfx.play(sound)
  flashID += 1; let id = flashID
  DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if id == flashID { fade(pill, 0, 0.6) } }
}
// the color's value, large: hex, rgb or oklch (C switches); the longer ones are set a little smaller
func setValue(_ c: V3) {
  let v = FORMATS[fmt](c)
  name.attributedStringValue = NSAttributedString(string: v, attributes: [
    .font: NSFont.systemFont(ofSize: fmt == 0 ? 56 : 40, weight: .semibold), .kern: fmt == 0 ? -1.0 : -0.5, .foregroundColor: name.textColor ?? .black])
}
func showChip(_ c: V3) {
  let k = ink(c), inkC = ns(k)
  let p = Pick(c: c, n: (picks.last?.n ?? 0) + 1, when: Date()); picks.append(p)
  let df = DateFormatter(); df.dateFormat = "MMM d, HH:mm"
  meta.stringValue = String(format: "%04d", p.n) + " · " + df.string(from: p.when)
  for l in [name, copied] { l.textColor = inkC }
  setValue(c)
  meta.textColor = ns(k, 0.78); paintChrome()
  NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](c), forType: .string)
  for v in [name, meta] as [NSView] { fade(v, 1, 0.5) }; chrome(true, 0.5)
  flash("✓  Copied " + FORMATS[fmt](c))
  out("    " + swatch(c) + bold(hexOf(c)) + "  " + dim("copied")); shownPicks += 1
}
func finishScan() {
  let w1 = mean(samples[0]), b = mean(samples[1]), w2 = mean(samples[2])
  let w = ((w1.0 + w2.0) / 2, (w1.1 + w2.1) / 2, (w1.2 + w2.2) / 2)
  let d = (max(w.0 - b.0, 0), max(w.1 - b.1, 0), max(w.2 - b.2, 0))
  let drift = abs(w1.1 - w2.1) / max(w.1 - b.1, 1e-6)          // the object moved if the two whites disagree
  if debug { out(String(format: "    brightness %.0f%%, headroom %.2f, room %.1f, white %.1f / %.1f, black %.1f, bounced X %.1f Y %.1f Z %.1f, drift %.0f%%, found by %@", setting * 100, edr, room, w1.1, w2.1, b.1, d.0, d.1, d.2, drift * 100, byKey ? "space" : "\(lockKind)")) }
  if d.1 < ref.1 * 0.07 {
    room = -1                      // nothing was there after all, so learn the room again from the lit page
    if lockKind == .probe && !byKey { probeCalibrated = true; probeDeltas = [probeLast * 1.2] }    // a probe that found "something" here shows what an empty probe looks like
    backToWatching(cool: 1.2); sfx.play("fail")
    if setting >= 0 && setting < 0.45 {
      note("Turn the brightness up", sub: "At this brightness the screen is too dim to light it. Above about half works best."); return
    }
    note("Nothing came back", sub: "Press it flat on the glass, right where it glows. Very dark things can't be read."); return
  }
  if drift > 0.3 {
    fails += 1; backToWatching(cool: 1.2); sfx.play("fail")
    if fails >= 2 { armed = false; liftHintAt = Date().addingTimeInterval(3); note("It kept moving", sub: "Take it away, then hold it still against the glass.") }
    else { note("It moved", sub: "Keep holding it still. Trying again.") }
    return
  }
  fails = 0
  if settingWhite {
    ref = d; UserDefaults.standard.set([d.0, d.1, d.2], forKey: "holdhue.white"); settingWhite = false; backToWatching(cool: 0.5); sfx.play("done"); haptic(.generic)
    armed = false; liftHintAt = Date().addingTimeInterval(3.5); note("White is set", sub: "Every color is now measured against it. Hold up anything."); return
  }
  progress(1, ""); fade(progWrap, 0, 0.9); scanWord("Got it", onBlack: false); sfx.play("done"); haptic(.generic)
  DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { if state == .pour { fade(prompt, 0, 0.7) } }   // the word fades as the color fills in
  lastBounce = d; newC = rgb(d); state = .pour; t0 = Date(); bg = (1, 1, 1); chip = nil
  armed = false; awayFrames = 0; liftHintAt = Date().addingTimeInterval(POUR + 3)
}

func quit() {
  if shownPicks > 0 { out() }
  out("  ✓ " + bold("Closed") + "  " + dim(picks.isEmpty ? "nothing measured" : "\(picks.count) color\(picks.count == 1 ? "" : "s") today"))
  if picks.count > 1 { out("    " + picks.suffix(10).map { swatch($0.c) }.joined()) }
  out()
  exit(0)
}
func toggleDeck() {
  guard state == .watching || state == .hold else { return }
  if state == .hold { backToWatching(cool: 0.5) }
  how.isHidden = true; roomView.isHidden = true
  deck.sel = max(0, min(picks.count, DECK_N) - 1); deck.isHidden.toggle(); deck.needsDisplay = true
  root.addSubview(hintBar, positioned: .above, relativeTo: deck)
  paintHints(hintInk()); layoutHints()
  if deck.isHidden { cooldownUntil = Date().addingTimeInterval(0.6) }
}
func cycleFormat() {
  guard state == .watching else { return }
  fmt = (fmt + 1) % FORMATS.count
  let target: V3? = deck.isHidden ? chip : deckPick()?.c
  if let c = target {
    if deck.isHidden { setValue(c) }
    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](c), forType: .string)
    flash("✓  Copied " + FORMATS[fmt](c), on: onDeck())
  }
  deck.needsDisplay = true
}
// the selected color in your colors (it shows the most recent ones)
func deckPick() -> Pick? {
  let shown = picks.suffix(DECK_N); guard !shown.isEmpty else { return nil }
  return shown[shown.startIndex + min(deck.sel, shown.count - 1)]
}
func toggleHow() {
  guard state == .watching || state == .hold else { return }
  if state == .hold { backToWatching(cool: 0.5) }
  deck.isHidden = true; roomView.isHidden = true
  if how.isHidden { how.refresh(); how.update(live) }
  how.isHidden.toggle(); sfx.play("tick")
  if how.isHidden { cooldownUntil = Date().addingTimeInterval(0.6) }
}
func toggleRoom() {
  guard state == .watching || state == .hold else { return }
  if state == .hold { backToWatching(cool: 0.5) }
  deck.isHidden = true; how.isHidden = true
  if roomView.isHidden { roomLK = []; roomXYZ = []; roomView.update() }     // fresh readings, not ones from before it opened
  roomView.isHidden.toggle(); sfx.play("tick")
  if roomView.isHidden { cooldownUntil = Date().addingTimeInterval(0.6) }
}
let WHITE: V3 = (1, 1, 1)
func onDeck() -> V3? { deck.isHidden ? nil : WHITE }
func deckCopy() {
  guard !deck.isHidden, let p = deckPick() else { return }
  NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](p.c), forType: .string)
  flash("✓  Copied " + FORMATS[fmt](p.c), on: WHITE)
}
// Command-C: copy what's shown, in the current format, without switching formats
func copyNow() {
  if !deck.isHidden { deckCopy(); return }
  guard state == .watching, let c = chip else { return }
  NSPasteboard.general.clearContents(); NSPasteboard.general.setString(FORMATS[fmt](c), forType: .string)
  flash("✓  Copied " + FORMATS[fmt](c))
}
// the keys take the chip's text color, or dark gray on the white page and over your colors
func hintInk() -> NSColor { deck.isHidden ? (chip.map { ns(ink($0)) } ?? NSColor(white: 0.2, alpha: 1)) : NSColor(white: 0.2, alpha: 1) }
func deleteFromDeck() {
  guard !deck.isHidden, let p = deckPick(), let i = picks.firstIndex(where: { $0.n == p.n && $0.when == p.when }) else { return }
  picks.remove(at: i); deck.sel = max(0, min(deck.sel, min(picks.count, DECK_N) - 1)); deck.needsDisplay = true; sfx.play("tick")
}
addHint("esc", "Quit") { if !roomView.isHidden { toggleRoom() } else if !how.isHidden { toggleHow() } else if !deck.isHidden { toggleDeck() } else { quit() } }
addHint("D", "Your colors") { sfx.play("tick"); toggleDeck() }
addHint("C", "Copy as hex, rgb or oklch") { cycleFormat() }
func setWhite() {
  guard state == .watching || state == .hold, !overlayOpen(), !noColorShown else { return }
  if state == .hold { backToWatching(cool: 0.5) }
  sfx.play("tick"); settingWhite = true; showLabels(false); msgUntil = nil; fade(arrow, 1)
  say("Hold something white against the top of the screen", sub: "Paper, a white shirt, a napkin. Every color is then measured against it.")
}
addHint("L", "Room light") { toggleRoom() }
addHint("?", "How it works") { toggleHow() }
func toggleSound() {
  sfx.on.toggle(); if !sfx.on { sfx.stopRise() } else { sfx.play("tick") }
  if let i = hintButtons.firstIndex(where: { $0.1 == "M" }) { hintButtons[i].2 = sfx.on ? "Sound on" : "Sound off" }
  paintHints(hintInk()); layoutHints()
}
addHint("M", "Sound on") { toggleSound() }
func follow() {
  guard state == .watching || state == .hold else { return }
  sfx.play("tick"); NSWorkspace.shared.open(URL(string: "https://github.com/Rishikhesh")!)
}
addHint("F", "Follow on GitHub") { follow() }
paintChrome(); sayIdle(); chrome(true, 0.8)
if ProcessInfo.processInfo.environment["HOLDHUE_AGAIN"] == nil {
  out("  ✓ " + bold("Open on your MacBook's screen"))
  out("    " + dim("Hold something against the top of the screen. Esc quits."))
  out()
}

NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
  let key = e.charactersIgnoringModifiers?.lowercased() ?? ""
  // with Command held, only the usual Mac shortcuts: Command-Q and Command-W quit, Command-C copies
  if e.modifierFlags.contains(.command) {
    if key == "q" || key == "w" { quit() } else if key == "c" { copyNow() }
    return nil
  }
  switch key {
  case "\u{1b}": if !roomView.isHidden { toggleRoom() } else if !how.isHidden { toggleHow() } else if !deck.isHidden { toggleDeck() } else { quit() }
  case "l": toggleRoom()
  case "?", "/", "h": toggleHow()
  case "q": quit()
  case "d": sfx.play("tick"); toggleDeck()
  case "c": cycleFormat()
  case "\r": deckCopy()
  case "m": toggleSound()
  case "f": follow()
  case "w": setWhite()
  case " ":   // measure now; the scan itself shows whether anything is there
    guard !overlayOpen(), !noColorShown, !dimBlocked, state == .watching || state == .hold else { break }
    measureNow = true
  default:
    if e.keyCode == 51 || e.keyCode == 117 { deleteFromDeck() }
    if e.keyCode == 123, !deck.isHidden { deck.sel = max(0, deck.sel - 1); deck.needsDisplay = true }
    if e.keyCode == 124, !deck.isHidden, !picks.isEmpty { deck.sel = min(min(picks.count, DECK_N) - 1, deck.sel + 1); deck.needsDisplay = true }
  }
  return nil
}
// ctrl-c in the terminal closes it the same way esc does, with the summary
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
  signal(sig, SIG_IGN)
  let src = DispatchSource.makeSignalSource(signal: sig, queue: .main); src.setEventHandler { quit() }; src.resume()
  signalSources.append(src)
}
// switched to another app mid-measurement: the screen light it was using is gone, so stop cleanly
NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
  if state == .hold || state == .scan { backToWatching(cool: 0.6); sfx.stopRise() }
}
// after the Mac sleeps or the display wakes, the room may have changed: learn it again
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
  room = -1; cooldownUntil = Date().addingTimeInterval(1); if state == .hold { backToWatching(cool: 1) }
}
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
  room = -1; cooldownUntil = Date().addingTimeInterval(1); if state == .hold { backToWatching(cool: 1) }
}
// The lid closed with a display plugged in, a display was plugged in or out, or the resolution changed. Checked
// again a second later, since the screens can disappear for a moment while macOS rearranges them.
func screensChanged() {
  guard let s = NSScreen.screens.first(where: isBuiltIn) else {
    if shownPicks > 0 { out() }
    out("  ↓ " + bold("The lid closed, so holdhue stopped")); out("    " + dim("Open it and run holdhue again.")); out()
    exit(0)
  }
  if s.frame.size != screen.frame.size {
    // a new resolution: start over, laid out for it (same process, so the terminal and the install folder stay)
    _ = setenv("HOLDHUE_AGAIN", "1", 1)
    let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
    var args = CommandLine.arguments.map { strdup($0) } + [nil]
    _ = execv(path, &args)
  } else if s.frame != win.frame { win.setFrame(s.frame, display: true) }
}
// This also fires whenever the screen's HDR range changes, which every scan causes, so it acts only when the
// built-in screen is really gone or has changed size.
NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
  DispatchQueue.main.asyncAfter(deadline: .now() + 1) { screensChanged() }
}
// if another app takes over the screen (Cmd-Tab, Mission Control), the window comes back when you return
NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
  win.makeKeyAndOrderFront(nil); cooldownUntil = Date().addingTimeInterval(0.6); if state == .hold { backToWatching(cool: 0.6) }
}

let start = Date()
Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in
  let now = Date(), t = now.timeIntervalSince(start), e = now.timeIntervalSince(t0)
  if let r = readXYZ() { live = r; sensorMissing = 0 }
  else { sensorMissing += 1; if sensorMissing % 60 == 0, let s = findSensor() { sensor = s } }   // lost (after sleep): find it again
  if now.timeIntervalSince(lastBrightCheck) > 0.25 { lastBrightCheck = now; brightNow = brightnessSetting() ?? -1 }
  // A sensor that still reads no color after 4 seconds of a lit white page only measures brightness (a MacBook
  // without True Tone). With the brightness very low it may just be too dark, so that waits for the brightness.
  if live.0 + live.1 + live.2 > 0 {
    sawColor = true
    if noColorShown { noColorShown = false; sayIdle() }
  } else if !sawColor && t > 4 && !(brightNow >= 0 && brightNow < 0.45) {
    if !noColorShown {
      noColorShown = true
      say("This Mac's light sensor can't see color", sub: "It needs a MacBook with True Tone: a MacBook Pro from 2018 on,\nor a MacBook Air from 2019 on. Press esc to quit.")
    }
    return
  }
  let v = live, mov = moving(now)
  let pulse = sin(t * .pi * 2 / 4.2)
  // The light at the top breathes in size, not brightness, because the sensor compares readings and needs a steady
  // light. It's fainter over a color, and brightens briefly for each probe in a lit room.
  let baseI = (chip == nil ? 1.4 : 0.5) + probeLevel(now) * (chip == nil ? 2.4 : 1.2)
  let baseR = chip == nil ? 92.0 + 10 * pulse : 70.0 + 7 * pulse
  var haloI = baseI, haloR = baseR, swellI = 0.0, swellR = baseR, breath = 0.0, scan = false, pourR = 0.0, rimI = 0.0
  if let m = msgUntil, now > m, state == .watching {
    msgUntil = nil
    if settingWhite { say("Hold something white against the top of the screen", sub: SUB) } else if !armed { fade(prompt, 0); fade(sub, 0) } else { sayIdle() }
  }
  switch state {
  case .watching, .hold:
    if overlayOpen() { prox = 0; break }
    // in the background, under another window, the screen saver or a sleeping display: nothing is lit to measure
    if !app.isActive || !win.occlusionState.contains(.visible) {
      if state == .hold { backToWatching(cool: 1) }
      prox *= 0.9; near = 0; measureNow = false; break
    }
    // too dim to light anything: say so, with a meter that fills as the brightness goes up (blocks below 45%,
    // clears at 50%, so it can't flicker at the line)
    if brightNow >= 0 && (brightNow < 0.45 || (dimBlocked && brightNow < 0.5)) {
      if !dimBlocked {
        dimBlocked = true; hintNow = "dim"; msgUntil = nil
        if state == .hold { state = .watching; sfx.stopRise() }
        showLabels(false); fade(arrow, 0); placeProgress(underSub: true); tintProgress(NSColor(white: 0.5, alpha: 1)); fade(progWrap, 1, 0.2)
        say("Turn the brightness up", sub: "It needs the screen at least halfway up to light what you hold. Press the brightness key a few times.")
      }
      progress(brightNow / 0.5, String(format: "Brightness %.0f%%  ·  needs 50%%", brightNow * 100))
      prox *= 0.9; near = 0; measureNow = false
      break
    }
    if dimBlocked {
      dimBlocked = false; hintNow = ""; fade(progWrap, 0, 0.3); flash("✓  Bright enough", sound: "lock")
      room = -1; cooldownUntil = now.addingTimeInterval(0.8); showLabels(true); resetProbe(now.addingTimeInterval(1.1))
      if armed { sayIdle() } else { fade(prompt, 0); fade(sub, 0) }
      break
    }
    recent.append(v.1); if recent.count > 30 { recent.removeFirst() }     // the last half second
    // being carried or tilted: pause, then relearn the room where it was set down
    if mov {
      if !wasMoving {
        wasMoving = true
        if state == .hold { state = .watching; showLabels(true); fade(progWrap, 0, 0.25); sfx.stopRise() }
        say("Set the Mac down to measure", gray: true); fade(arrow, 0); msgUntil = nil
      }
      near = 0; measureNow = false; prox *= 0.9; room = -1; cooldownUntil = now.addingTimeInterval(0.8)
      resetProbe(now.addingTimeInterval(1.1))
      break
    }
    if wasMoving { wasMoving = false; hintNow = "moved"; msgUntil = now.addingTimeInterval(0.01) }
    if now < cooldownUntil { prox *= 0.9; break }
    if room < 0 { room = v.1; recent = [v.1] }
    var probeLock = false
    if probing() {
      if let there = probe(now, v.1) {
        hits = there ? hits + 1 : 0; nopes = there ? 0 : nopes + 1; lastProbe = there
        probeSaysThere = hits >= 2 || (there && probeStrong)
        // the level says something is there (or covering), but two probes in a row find nothing: the room's own
        // light changed (a lamp switched on or off, a cloud), so take the new level as the room
        if !there && nopes >= 2 && ((v.1 < coverLine() && !armed) || v.1 > presentLine()) {
          room = v.1; recent = [v.1]; if !armed { armed = true; fails = 0 }
        }
        probeLock = there && probeStrong && armed && now.timeIntervalSince(lastCancel) > 0.6    // a clear answer: measure now
      }
      // the probe's answer holds only while the reading stays near where it was when the probe ran
      if probeSaysThere && abs(v.1 - probeBase) > 0.35 * probeBase + 3 { probeSaysThere = false; hits = 0 }
    } else if state == .watching {
      if probeAt < now.addingTimeInterval(0.3) { probeAt = now.addingTimeInterval(0.3) }
      probePre = []; probeTop = []; probeSaysThere = false; hits = 0
    }
    // while a probe brightens the glow, its light reaches the sensor too, so the level means nothing until it's over
    let quiet = !(probing() && inProbe(now))
    if !quiet && !recent.isEmpty { recent.removeLast() }
    let low = v.1 < coverLine()
    let present = v.1 > presentLine() || low || probeSaysThere, away = v.1 < awayLine() && !low
    if quiet && state == .watching {
      if v.1 < room && !low && !lit() { room += 0.15 * (v.1 - room) }   // darker: follow quickly (dim rooms)
      else if away { room += 0.02 * (v.1 - room) }                      // follows the room's light while nothing is close
      else if !present { room += 0.002 * (v.1 - room) }                 // and, slowly, a room that got brighter
    }
    let lo = recent.min() ?? 0, hi = recent.max() ?? 0, steady = recent.count >= 20 && hi - lo < max(0.25 * hi, 1.5)
    if quiet { awayFrames = away ? awayFrames + 1 : 0 }
    // taken away for 0.3 s (and, in a lit room, the last probe agrees): ready to measure the next thing
    if !armed && awayFrames > 18 && (!lit() || lastProbe == false) {
      armed = true; fails = 0
      if msgUntil == nil { hintNow = ""; if settingWhite { say("Hold something white against the top of the screen", sub: SUB) } else { sayIdle() } }
    }
    // so it never gets stuck waiting: if something still seems to be there 5 s after the hint, unchanged, and no
    // probe agrees, the room level is wrong, so learn it again and get ready
    if !armed && present && steady && now > liftHintAt.addingTimeInterval(5) && !probeSaysThere {
      room = v.1; armed = true; fails = 0; liftHintAt = .distantFuture
      if msgUntil == nil { hintNow = ""; sayIdle() }
    }
    // how close it is, which sets how far the glow reaches down the screen; a margin above the room keeps small
    // changes from moving it
    var target = min(1, max(0, (v.1 - room - max(room * 0.2, 3)) / max(room * 0.6, 6)))
    if lit() { target = max(target, min(1, max(0, (room * 0.8 - v.1) / (room * 0.35)))) }
    if !armed { target = 0 }
    if quiet { prox += (target - prox) * 0.12 }
    if state == .watching {
      if quiet { near = armed && present && steady ? near + 1 : 0 } else if probeSaysThere && armed { near += 1 }
      if probeLock || (near > 12 && now.timeIntervalSince(lastCancel) > 0.6) || measureNow {
        lockKind = probeLock ? .probe : v.1 > presentLine() ? .rise : low ? .cover : .probe; byKey = measureNow && !probeLock
        state = .hold; t0 = now; msgUntil = nil; showLabels(false); hintNow = ""
        placeProgress(underSub: false); tintProgress(NSColor(white: 0.45, alpha: 1)); progress(0, ""); fade(progWrap, 1, 0.2); fade(sub, 0)
        say(settingWhite ? "Hold the white thing still" : "Hold still", gray: true); fade(arrow, 0)
        sfx.play("lock"); sfx.rise(); haptic(.alignment)
      }
    } else if !measureNow && ((lockKind == .rise && v.1 < room + 0.8 * (presentLine() - room)) || (lockKind == .cover && v.1 > room * 0.8)) {
      // pulled away before the scan started (when a probe found it, the level can't tell it's gone; the scan will)
      state = .watching; near = 0; lastCancel = now; showLabels(true); fade(progWrap, 0, 0.25); sfx.stopRise()
      if settingWhite { say("Hold something white against the top of the screen", sub: SUB) } else if chip == nil { sayIdle() } else { say("Hold up the next thing", gray: true) }
    } else if e > HOLD { measureNow = false; startScan() }
    else { progress(e / TOTAL, "") }
    // hints while you hold something up, shown only when it's ready to measure and nothing else is on screen
    var hint = ""
    if state == .watching && msgUntil == nil {
      if !armed { hint = present && now > liftHintAt ? "lift" : "" }
      else { hint = present ? (steady ? "" : "still") : (target > 0.25 ? "closer" : "") }
    }
    if hint != hintNow {
      hintNow = hint
      switch hint {
      case "closer": say("Closer", sub: "Press it flat on the glass where it glows, or press space."); fade(arrow, 1)
      case "still": say("Hold it still", gray: true); fade(arrow, 0)
      case "lift": say("Take it away to measure the next thing", gray: true); fade(arrow, 0)
      default:
        if state == .watching {
          if !armed { fade(prompt, 0); fade(sub, 0) }
          else if settingWhite { say("Hold something white against the top of the screen", sub: SUB) } else { sayIdle() }
        }
      }
    }
    swellI = prox * 3.6; swellR = baseR + prox * 230
    if state == .hold { haloI += 1.2 * min(1, e / HOLD); haloR += 40 * min(1, e / HOLD) }   // the glow builds just before the scan
  case .scan:
    scan = true; haloI = 0
    if mov { backToWatching(cool: 1); sfx.play("fail"); note("The Mac moved", sub: "Keep it still while it measures."); break }
    var acc0 = 0.0, step = 0
    while step < STEPS.count && e >= acc0 + STEPS[step] { acc0 += STEPS[step]; step += 1 }
    if step >= STEPS.count { finishScan(); break }
    let x = e - acc0
    if step != lastStep {
      lastStep = step
      if step == 1 { haptic(.levelChange); sfx.play("blink"); scanWord("Reading the room", onBlack: true); track.backgroundColor = NSColor(white: 0.42, alpha: 0.3).cgColor }
      else if step == 2 { sfx.play("tick"); scanWord("Reading its color", onBlack: false); track.backgroundColor = NSColor(white: 0.45, alpha: 0.25).cgColor }
    }
    let page = 1 / scanPeak
    switch step {
    case 0: breath = page + (1 - page) * ease(x / 0.3)       // from page white up to full HDR white
    case 1: breath = 1 - ease(x / RAMP)                      // the blink
    default: breath = ease(x / RAMP)
    }
    if x > STEPS[step] - TAIL { samples[step].append(v) }
    progress((HOLD + e) / TOTAL, "")
    // As the answer comes in: once there's a white reading, the progress line takes on the color (at first with no
    // room light taken out, then against the black reading). The pour finishes it.
    if !samples[0].isEmpty {
      let w = mean(samples[0] + samples[2]), b = samples[1].isEmpty ? (0.0, 0.0, 0.0) : mean(samples[1])
      let est = (max(0, w.0 - b.0), max(0, w.1 - b.1), max(0, w.2 - b.2))
      if est.1 > ref.1 * 0.07 {
        let c = ns(rgb(est))
        CATransaction.begin(); CATransaction.setAnimationDuration(0.35); fill.backgroundColor = c.cgColor; CATransaction.commit()
      }
    }
  case .pour:
    let q = ease(e / POUR), R = hypot(Double(W) / 2, Double(H)) * 1.12 * (q * 0.97 + 0.03)
    pourR = R; rimI = 2.6 * pow(1 - q, 1.5); haloI = (1 - q) * 3; haloR = 160
    if e > POUR {
      chip = newC; bg = newC; showChip(newC); fade(prompt, 0); fade(sub, 0)
      state = .watching; near = 0; prox = 0; recent = []; hintNow = ""; resetProbe(now.addingTimeInterval(0.6))
    }
  }
  let s = light.window?.backingScaleFactor ?? 2
  let bgL = linV(bg), pc = linV(newC), mk = linV(chip.map { ink($0) } ?? (0.07, 0.07, 0.07))
  light.render([Float(swellI), Float(swellR * Double(s)), Float(t), Float(haloI), Float(haloR * Double(s)), Float(breath), scan ? 1 : 0,
                Float(pourR * Double(s)), Float(rimI), Float(W * s / 2), Float(16 * s), Float(scanPeak),
                Float(bgL.0), Float(bgL.1), Float(bgL.2), 1, Float(pc.0), Float(pc.1), Float(pc.2), 1,
                Float(mk.0), Float(mk.1), Float(mk.2), Float(state == .hold ? 1 : prox)])
  if now.timeIntervalSince(lastSensorText) > 0.12 {
    lastSensorText = now
    sensorL.stringValue = String(format: "sensor  X %5.1f  Y %5.1f  Z %5.1f   camera off", live.0, live.1, live.2)
    if !how.isHidden { how.update(live) }
    if !roomView.isHidden { roomView.update() }
  }
}
app.run()
