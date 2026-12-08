import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let size = NSSize(width: 1096, height: 678)
let image = NSImage(size: size)
var layout = "size 1096 678\nlcd 56 98 600 160\nwheel 884 216 61\n"
var mapping = ""
let paper = NSColor(srgbRed: 0.92, green: 0.92, blue: 0.88, alpha: 1)
let ink = NSColor(srgbRed: 0.11, green: 0.15, blue: 0.16, alpha: 1)
let dark = NSColor(srgbRed: 0.14, green: 0.20, blue: 0.21, alpha: 1)
let border = NSColor(srgbRed: 0.73, green: 0.75, blue: 0.69, alpha: 1)
let accent = NSColor(srgbRed: 0.79, green: 0.36, blue: 0.20, alpha: 1)
let slate = NSColor(srgbRed: 0.24, green: 0.33, blue: 0.34, alpha: 1)
func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> NSRect { NSRect(x: x, y: y, width: w, height: h) }
func box(_ r: NSRect, _ color: NSColor, radius: CGFloat = 8) {
    color.setFill()
    NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
}
func label(_ s: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: NSColor = ink,
           _ weight: NSFont.Weight = .regular) {
    (s as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
}
func key(_ name: String, _ col: Int, _ row: Int, _ binding: String, _ x: Int, _ y: Int,
         _ w: Int = 89, _ h: Int = 44) {
    mapping += "cell \(col) \(row) \(name)\nkey \(binding) \(col) \(row)\n"
    layout += "btn \"\(name)\" \(x) \(y) \(w) \(h)\n"
    box(rect(x, y, w, h), name == "MODE" ? accent : paper)
    label(name, CGFloat(x + 10), CGFloat(y + 7), 12, ink, .semibold)
    label(binding, CGFloat(x + 10), CGFloat(y + 24), 9, ink)
}

image.lockFocusFlipped(true)
box(rect(0, 0, 1096, 678), paper, radius: 0)
label("MPC1000", 39, 23, 31, ink, .bold)
label("Firmware test bench", 212, 37, 15)
label("SH7727  /  16 MB  /  44.1 kHz", 698, 29, 14, slate, .medium)
box(rect(36, 77, 640, 249), dark, radius: 13)
box(rect(54, 96, 604, 164), slate, radius: 0)
let fkeys = [(1, 3), (1, 4), (1, 5), (2, 5), (2, 4), (2, 3)]
for (i, pair) in fkeys.enumerated() {
    key("F\(i+1)", pair.0, pair.1, "F\(i+1)", 55+i*101, 274, 95, 43)
}
box(rect(704, 77, 356, 249), border, radius: 13)
label("NAVIGATION", 724, 94, 13, ink, .semibold)
key("MODE", 0, 2, "M", 724, 117, 93)
key("MAIN", 0, 5, "Home", 827, 117, 93)
key("WINDOW", 0, 3, "W", 930, 117, 110)
key("UP", 0, 0, "Up", 724, 177, 76)
key("LEFT", 0, 4, "Left", 724, 231, 76)
key("RIGHT", 3, 0, "Right", 964, 177, 76)
key("DOWN", 0, 1, "Down", 964, 231, 76)
box(rect(821, 153, 126, 126), slate, radius: 63)
label("DATA WHEEL", 839, 292, 13, ink, .semibold)
label("PADS", 37, 344, 15, ink, .semibold)
label("Hold M and press 2 to open Load", 724, 344, 14)
let keys = Array("12345678QYUIJKLN")
for pad in 1...16 {
    let x = 38 + ((pad-1) % 4) * 161
    let y = 377 + (3 - (pad-1)/4) * 65
    let binding = String(keys[pad-1])
    layout += "pad \(pad) \(x) \(y) 150 55\n"
    mapping += "padkey \(pad) \(binding)\n"
    box(rect(x,y,150,55), slate)
    label(String(format: "%02d", pad), CGFloat(x+11), CGFloat(y+10), 23, paper, .semibold)
    label(binding, CGFloat(x+126), CGFloat(y+30), 11, paper)
}
box(rect(704, 377, 356, 250), dark, radius: 13)
label("TRANSPORT", 724, 394, 13, paper, .semibold)
key("STOP", 4, 0, "Space", 724, 421, 97)
key("PLAY", 4, 6, "P", 830, 421, 97)
key("PLAY START", 3, 6, "Return", 936, 421, 104)
key("REC", 4, 2, "R", 724, 477, 97)
key("OVERDUB", 4, 4, "O", 830, 477, 97)
key("SHIFT", 4, 5, "S", 936, 477, 104)
key("BANK A", 1, 6, "F7", 724, 561, 75)
key("BANK B", 1, 0, "F8", 804, 561, 75)
key("BANK C", 2, 0, "F9", 884, 561, 75)
key("BANK D", 2, 6, "F10", 964, 561, 76)
image.unlockFocus()
guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
      let bmp = bitmap.representation(using: .bmp, properties: [:]) else { fatalError("skin encoding failed") }
try bmp.write(to: out.appendingPathComponent("skin.bmp"))
try layout.write(to: out.appendingPathComponent("skin_layout.txt"), atomically: true, encoding: .utf8)
try mapping.write(to: out.appendingPathComponent("panel-map.txt"), atomically: true, encoding: .utf8)
