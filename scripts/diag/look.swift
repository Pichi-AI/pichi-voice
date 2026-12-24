// Run on the Mac, next to a normal call in the browser:  swift look.swift
// Reads the call window through Accessibility and screenshots. It never joins, clicks or types.
import AppKit
import ApplicationServices
import Foundation
import ImageIO
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

let hosts = ["meet.google.com": "meet", "telemost.yandex.ru": "telemost", "telemost.yandex.com": "telemost"]
let browsers = ["com.google.Chrome", "ru.yandex.desktop.yandex-browser", "com.microsoft.edgemac",
                "com.brave.Browser", "company.thebrowser.Browser", "org.chromium.Chromium", "com.apple.Safari"]
let sampleStep = 0.4, shotStep = 1.0, settle = 1.5, nodeLimit = 9000

// MARK: Reading

struct Node {
    let element: AXUIElement
    var role = "", label = "", value = "", classes: [String] = [], domID = ""
    var frame = CGRect.zero, depth = 0, parent = -1
}

func text(_ raw: AnyObject) -> String {
    if let s = raw as? NSString { return s.description }
    if let n = raw as? NSNumber { return n.stringValue }
    if let u = raw as? NSURL { return (u as URL).absoluteString }
    return ""
}

func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var out: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, NSString(string: name) as CFString, &out) == .success else { return nil }
    return out as AnyObject?
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, "AXChildren").flatMap { $0 as? [AXUIElement] } ?? []
}

func frame(_ raw: AnyObject) -> CGRect {
    var rect = CGRect.zero
    guard CFGetTypeID(raw) == AXValueGetTypeID() else { return rect }
    _ = AXValueGetValue(raw as! AXValue, .cgRect, &rect)
    return rect
}

let wanted = ["AXRole", "AXTitle", "AXDescription", "AXValue", "AXHelp", "AXDOMClassList", "AXDOMIdentifier", "AXFrame", "AXChildren"]
let wantedNames = NSArray(array: wanted.map { NSString(string: $0) })

func read(_ element: AXUIElement, depth: Int, parent: Int) -> (Node, [AXUIElement])? {
    var out: CFArray?
    let options = AXCopyMultipleAttributeOptions()
    guard AXUIElementCopyMultipleAttributeValues(element, wantedNames as CFArray, options, &out) == .success,
          let array = out as NSArray?, array.count == wanted.count else { return nil }
    let v = array.map { $0 as AnyObject }
    var node = Node(element: element)
    node.role = text(v[0]); node.depth = depth; node.parent = parent
    node.label = [text(v[1]), text(v[2]), text(v[4])].filter { !$0.isEmpty }.joined(separator: " / ")
    node.value = text(v[3])
    node.classes = (v[5] as? NSArray)?.map { text($0 as AnyObject) }.filter { !$0.isEmpty } ?? []
    node.domID = text(v[6]); node.frame = frame(v[7])
    return (node, (v[8] as? [AXUIElement]) ?? [])
}

/// Parents always precede their children in the result.
func tree(_ root: AXUIElement) -> [Node] {
    var nodes: [Node] = [], queue: [(AXUIElement, Int, Int)] = [(root, 0, -1)], next = 0
    while next < queue.count, nodes.count < nodeLimit {
        let (element, depth, parent) = queue[next]; next += 1
        guard let (node, kids) = read(element, depth: depth, parent: parent) else { continue }
        nodes.append(node)
        if depth < 80 { for kid in kids { queue.append((kid, depth + 1, nodes.count - 1)) } }
    }
    return nodes
}

struct Call { let app: AXUIElement, pid: pid_t, window: AXUIElement, area: AXUIElement, areaDepth: Int, host: String, browser: String }

func findCalls() -> [Call] {
    var calls: [Call] = []
    for running in NSWorkspace.shared.runningApplications {
        guard let id = running.bundleIdentifier, browsers.contains(where: { id == $0 || id.hasPrefix($0 + ".app.") }) else { continue }
        let app = AXUIElementCreateApplication(running.processIdentifier)
        _ = AXUIElementSetMessagingTimeout(app, 2)
        let windows = attribute(app, "AXWindows").flatMap { $0 as? [AXUIElement] } ?? []
        for window in windows {
            var queue = [(window, 0)], next = 0
            while next < queue.count, next < 3000 {
                let (element, depth) = queue[next]; next += 1
                if attribute(element, "AXRole").map(text) == "AXWebArea" {
                    let url = attribute(element, "AXURL").map(text) ?? ""
                    if let host = URL(string: url)?.host?.lowercased(), hosts[host] != nil {
                        calls.append(Call(app: app, pid: running.processIdentifier, window: window, area: element,
                                          areaDepth: depth, host: host, browser: id))
                    }
                    continue
                }
                if depth < 25 { for kid in children(element) { queue.append((kid, depth + 1)) } }
            }
        }
    }
    return calls
}

// MARK: People

func fold(_ s: String) -> String {
    s.lowercased().replacingOccurrences(of: "ё", with: "е").replacingOccurrences(of: "\u{a0}", with: " ")
}

/// Replace names with letters so the report can be shared.
func mask(_ s: String, _ names: [String]) -> String {
    var result = s.replacingOccurrences(of: "\u{a0}", with: " ").replacingOccurrences(of: "\n", with: " ")
    for (i, name) in names.enumerated().sorted(by: { $0.element.count > $1.element.count }) {
        result = result.replacingOccurrences(of: name, with: "{\(letter(i))}", options: [.caseInsensitive, .diacriticInsensitive])
    }
    return result
}

func letter(_ i: Int) -> String { String(UnicodeScalar(UInt8(65 + i))) }

struct Tile { let person: Int, name: Int, root: Int, members: [Int] }

/// A tile is the largest group around a name that mentions nobody else from the list.
func tiles(_ nodes: [Node], _ names: [String]) -> [Tile] {
    let keys = names.map(fold)
    var own = [Set<Int>](repeating: [], count: nodes.count), kids = [[Int]](repeating: [], count: nodes.count)
    for (i, node) in nodes.enumerated() {
        let content = fold(node.label + " " + node.value)
        for (k, key) in keys.enumerated() where content.contains(key) { own[i].insert(k) }
        if node.parent >= 0 { kids[node.parent].append(i) }
    }
    var below = own
    for i in nodes.indices.reversed() where nodes[i].parent >= 0 { below[nodes[i].parent].formUnion(below[i]) }
    var result: [Tile] = [], used = Set<Int>()
    for i in nodes.indices where own[i].count == 1 {
        let person = own[i].first!
        var root = i, steps = 0
        while nodes[root].parent > 0, below[nodes[root].parent] == [person], steps < 14 { root = nodes[root].parent; steps += 1 }
        // With one visible name the whole page would qualify; keep only a compact block.
        if below[0].count < 2 { root = i; for _ in 0..<4 where nodes[root].parent > 0 { root = nodes[root].parent } }
        guard used.insert(root).inserted else { continue }
        var members: [Int] = [], stack = [root]
        while let n = stack.popLast(), members.count < 400 { members.append(n); stack += kids[n] }
        result.append(Tile(person: person, name: i, root: root, members: members))
    }
    return result
}

/// Everything a tile currently says about its person, without the person's name.
func signs(_ nodes: [Node], _ tile: Tile, _ names: [String]) -> Set<String> {
    var result = Set<String>()
    for i in tile.members {
        let n = nodes[i], role = n.role
        result.insert("элемент \(role)")
        for c in n.classes { result.insert("класс .\(c) (\(role))") }
        let label = mask(n.label, names).replacingOccurrences(of: "{\(letter(tile.person))}", with: "{имя}")
        if !label.isEmpty { result.insert("подпись «\(label.prefix(90))» (\(role))") }
        let value = mask(n.value, names).replacingOccurrences(of: "{\(letter(tile.person))}", with: "{имя}")
        if !value.isEmpty { result.insert("значение «\(value.prefix(90))» (\(role))") }
    }
    return result
}

// MARK: Screenshot

struct Shot { let pixels: [UInt8], width: Int, height: Int, bounds: CGRect
    func at(_ x: Int, _ y: Int) -> [Double] { let o = (y * width + x) * 4; return [Double(pixels[o]), Double(pixels[o + 1]), Double(pixels[o + 2])] }
}

func windowNumber(_ call: Call) -> (Int, CGRect)? {
    let target = attribute(call.window, "AXFrame").map(frame) ?? .zero
    let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for row in list {
        guard (row["kCGWindowOwnerPID"] as? NSNumber)?.int32Value == call.pid, (row["kCGWindowLayer"] as? NSNumber)?.intValue == 0,
              let id = (row["kCGWindowNumber"] as? NSNumber)?.intValue, let b = row["kCGWindowBounds"] as? [String: Any],
              let x = (b["X"] as? NSNumber)?.doubleValue, let y = (b["Y"] as? NSNumber)?.doubleValue,
              let w = (b["Width"] as? NSNumber)?.doubleValue, let h = (b["Height"] as? NSNumber)?.doubleValue else { continue }
        let r = CGRect(x: x, y: y, width: w, height: h)
        if abs(r.minX - target.minX) < 3, abs(r.minY - target.minY) < 3, abs(r.width - target.width) < 3, abs(r.height - target.height) < 3 { return (id, r) }
    }
    return nil
}

let shotFile = NSTemporaryDirectory() + "vks-look-\(getpid()).png"

/// Foundation's waitUntilExit has no time limit, so the child is polled instead.
func launch(_ path: String, _ arguments: [String], limit: Double) -> Bool {
    var pid = pid_t(), status: Int32 = 0
    var argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    guard posix_spawn(&pid, path, nil, nil, &argv, environ) == 0 else { return false }
    let end = Date().addingTimeInterval(limit)
    while Date() < end {
        if waitpid(pid, &status, WNOHANG) == pid { return status == 0 }
        usleep(5000)
    }
    kill(pid, SIGKILL); waitpid(pid, &status, 0)
    return false
}

/// The picture is measured and deleted at once.
func shoot(_ call: Call) -> Shot? {
    guard let (id, bounds) = windowNumber(call) else { return nil }
    defer { try? FileManager.default.removeItem(atPath: shotFile) }
    guard launch("/usr/sbin/screencapture", ["-x", "-o", "-l\(id)", shotFile], limit: 3) else { return nil }
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: shotFile) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    let w = image.width, h = image.height
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
        guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h)); return true
    }
    return drawn ? Shot(pixels: pixels, width: w, height: h, bounds: bounds) : nil
}

/// Average colour of a thin line `inset` points inside the frame (negative: outside).
func border(_ shot: Shot, _ rect: CGRect, inset: Double) -> [Double]? {
    let scale = Double(shot.width) / Double(shot.bounds.width)
    let r = rect.insetBy(dx: inset, dy: inset)
    let x0 = Int(Double(r.minX - shot.bounds.minX) * scale), x1 = Int(Double(r.maxX - shot.bounds.minX) * scale)
    let y0 = Int(Double(r.minY - shot.bounds.minY) * scale), y1 = Int(Double(r.maxY - shot.bounds.minY) * scale)
    guard x0 >= 0, y0 >= 0, x1 < shot.width, y1 < shot.height, x1 - x0 > 20, y1 - y0 > 20 else { return nil }
    var sum = [0.0, 0.0, 0.0], count = 0.0
    // Skip the corners: tiles are usually rounded.
    func add(_ x: Int, _ y: Int) { let c = shot.at(x, y); for i in 0..<3 { sum[i] += c[i] }; count += 1 }
    for x in stride(from: x0 + (x1 - x0) / 5, to: x1 - (x1 - x0) / 5, by: 3) { add(x, y0); add(x, y1) }
    for y in stride(from: y0 + (y1 - y0) / 5, to: y1 - (y1 - y0) / 5, by: 3) { add(x0, y); add(x1, y) }
    return count > 0 ? sum.map { $0 / count } : nil
}

func borders(_ shot: Shot, _ nodes: [Node], _ tile: Tile) -> [String: [Double]] {
    var result: [String: [Double]] = [:], seen: [CGRect] = [], i = tile.name, level = 0
    while i >= 0, level < 8 {
        let f = nodes[i].frame
        if f.width >= 90, f.height >= 60, !seen.contains(f) {
            seen.append(f)
            for inset in [-3.0, 1.0, 4.0] { if let c = border(shot, f, inset: inset) { result["рамка \(seen.count), отступ \(Int(inset))"] = c } }
        }
        if i == tile.root { break }
        i = nodes[i].parent; level += 1
    }
    return result
}

let gridColumns = 16, gridRows = 10

/// Average colour of every cell of a tile, to find a sound icon anywhere inside it.
func cells(_ shot: Shot, _ rect: CGRect) -> [[Double]]? {
    guard rect.width >= 90, rect.height >= 60 else { return nil }
    let scale = Double(shot.width) / Double(shot.bounds.width)
    let left = Double(rect.minX - shot.bounds.minX) * scale, top = Double(rect.minY - shot.bounds.minY) * scale
    let cellWidth = Double(rect.width) * scale / Double(gridColumns), cellHeight = Double(rect.height) * scale / Double(gridRows)
    var result: [[Double]] = []
    for row in 0..<gridRows {
        for column in 0..<gridColumns {
            let x0 = max(0, Int(left + Double(column) * cellWidth)), x1 = min(shot.width, Int(left + Double(column + 1) * cellWidth))
            let y0 = max(0, Int(top + Double(row) * cellHeight)), y1 = min(shot.height, Int(top + Double(row + 1) * cellHeight))
            var sum = [0.0, 0.0, 0.0], count = 0.0
            for y in stride(from: y0, to: max(y0, y1), by: 2) {
                for x in stride(from: x0, to: max(x0, x1), by: 2) {
                    let c = shot.at(x, y)
                    for i in 0..<3 { sum[i] += c[i] }
                    count += 1
                }
            }
            result.append(count > 0 ? sum.map { $0 / count } : [0, 0, 0])
        }
    }
    return result
}

// MARK: Scoring

struct Sample { let time: Double, marked: Int, settled: Bool, signs: [Int: Set<String>], colours: [Int: [String: [Double]]], cells: [Int: [[Double]]] }
struct Score { let sign: String, positive: Bool, whenSpeaking: Double, whenNot: Double
    var gain: Double { abs(whenSpeaking - whenNot) } }

/// Every person is compared only with themselves: tiles differ from each other even in silence.
func scores(_ samples: [Sample]) -> [Score] {
    var speaking: [String: [Double]] = [:], quiet: [String: [Double]] = [:], people = 0
    for person in Set(samples.flatMap { $0.signs.keys }) {
        let own = samples.filter { $0.settled && $0.signs[person] != nil }
        let yes = own.filter { $0.marked == person }.compactMap { $0.signs[person] }
        let no = own.filter { $0.marked != person }.compactMap { $0.signs[person] }
        guard yes.count >= 3, no.count >= 3 else { continue }
        people += 1
        for sign in (yes + no).reduce(into: Set<String>(), { $0.formUnion($1) }) {
            speaking[sign, default: []].append(Double(yes.filter { $0.contains(sign) }.count) / Double(yes.count))
            quiet[sign, default: []].append(Double(no.filter { $0.contains(sign) }.count) / Double(no.count))
        }
    }
    guard people > 0 else { return [] }
    return speaking.keys.map { sign in
        let a = speaking[sign, default: []].reduce(0, +) / Double(people), b = quiet[sign, default: []].reduce(0, +) / Double(people)
        return Score(sign: sign, positive: a >= b, whenSpeaking: a, whenNot: b)
    }.sorted { $0.gain != $1.gain ? $0.gain > $1.gain : $0.sign < $1.sign }
}

/// -1: nobody, -2: several people at once.
func detected(_ s: Sample, _ score: Score) -> Int {
    let who = s.signs.filter { $0.value.contains(score.sign) == score.positive }.map(\.key)
    return who.count == 1 ? who[0] : (who.isEmpty ? -1 : -2)
}

func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }

// MARK: Run

func say(_ s: String) { print(s); fflush(stdout) }
func stop(_ s: String) -> Never { say(s); exit(1) }

let promptKey = NSString(string: "AXTrustedCheckOptionPrompt")
guard AXIsProcessTrustedWithOptions(NSDictionary(dictionary: [promptKey: NSNumber(value: true)]) as CFDictionary) else {
    stop("Нет доступа. Системные настройки → Конфиденциальность и безопасность → Универсальный доступ → включи Терминал. Потом полностью закрой Терминал и запусти скрипт снова.")
}
let canShoot = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
if !canShoot { say("Нет разрешения «Запись экрана» для Терминала: цвет рамок проверить не смогу, остальное работает.") }

let calls = findCalls()
guard let call = calls.first else {
    stop("Не нашла открытый звонок Google Meet или Телемост. Вкладка звонка должна быть активной в своём окне, окно не свёрнуто.")
}
if calls.count > 1 { say("Нашла несколько окон со звонком, беру первое: \(call.host).") }

// The page tree is built by the browser only on request. Compare what is visible before and after.
let plainCount = tree(call.area).count
_ = AXUIElementSetAttributeValue(call.app, NSString(string: "AXManualAccessibility") as CFString, NSNumber(value: true))
Thread.sleep(forTimeInterval: 2)
let manualCount = tree(call.area).count
let oldEnhanced = attribute(call.app, "AXEnhancedUserInterface").map(text) == "1"
_ = AXUIElementSetAttributeValue(call.app, NSString(string: "AXEnhancedUserInterface") as CFString, NSNumber(value: true))
Thread.sleep(forTimeInterval: 2)
let enhancedCount = tree(call.area).count
say("Звонок: \(call.host). Элементов на странице: \(plainCount) → \(manualCount) → \(enhancedCount).")

say("\nИмена участников через запятую, точно как подписаны на экране (хотя бы двое). Своё тоже впиши:")
let names = (readLine() ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
guard names.count >= 2, names.count <= 9 else { stop("Нужно от 2 до 9 имён.") }
let first = tree(call.area), firstTiles = tiles(first, names)
for (i, name) in names.enumerated() {
    say("  \(i + 1) — \(name): \(firstTiles.contains { $0.person == i } ? "вижу" : "НЕ вижу на странице")")
}
say("""

Поставь окно звонка и Терминал рядом, чтобы звонок был виден. Терминал должен быть активным.
Когда кто-то начинает говорить, нажми его цифру. Когда все молчат — 0. Закончить — q.
Нужно, чтобы каждый говорил 2–3 раза секунд по 10, и были паузы. Всего 2–3 минуты.
""")

var saved = termios(); let isTerminal = tcgetattr(0, &saved) == 0
if isTerminal {
    var raw = saved
    raw.c_lflag &= ~tcflag_t(ICANON | ECHO)
    withUnsafeMutableBytes(of: &raw.c_cc) { $0[Int(VMIN)] = 0; $0[Int(VTIME)] = 0 }
    _ = tcsetattr(0, TCSANOW, &raw)
}
func restore() {
    if isTerminal { _ = tcsetattr(0, TCSANOW, &saved) }
    if !oldEnhanced { _ = AXUIElementSetAttributeValue(call.app, NSString(string: "AXEnhancedUserInterface") as CFString, NSNumber(value: false)) }
}
var quit = false
signal(SIGINT) { _ in quit = true }

var samples: [Sample] = [], marked = -3, changedAt = 0.0, lastShot = 0.0, lastNodes = first, shots = 0, missed = 0
var previous: [Int: Set<String>] = [:], readTimes: [Double] = []
let began = Date()
while !quit {
    let now = Date().timeIntervalSince(began)
    var byte: UInt8 = 0
    var poll = pollfd(fd: 0, events: Int16(POLLIN), revents: 0)
    while Glue.poll(&poll) > 0 {
        guard read(0, &byte, 1) == 1 else { quit = true; break }
        if byte == 113 || byte == 81 { quit = true }
        let digit = Int(byte) - 48
        if digit >= 0, digit <= names.count { marked = digit - 1; changedAt = now
            say("  \(Int(now)) с: \(digit == 0 ? "тишина" : names[digit - 1])") }
        poll.revents = 0
    }
    if quit { break }
    let nodes = tree(call.area)
    if nodes.isEmpty { say("Окно звонка больше не читается, заканчиваю."); break }
    let found = tiles(nodes, names)
    readTimes.append(Date().timeIntervalSince(began) - now)
    var current: [Int: Set<String>] = [:]
    for tile in found { current[tile.person, default: []].formUnion(signs(nodes, tile, names)) }
    var withMotion = current
    for (person, set) in current { if let old = previous[person], old != set { withMotion[person]?.insert("что-то меняется в плитке") } }
    previous = current; lastNodes = nodes
    var colours: [Int: [String: [Double]]] = [:], grid: [Int: [[Double]]] = [:]
    if canShoot, missed < 3, now - lastShot >= shotStep {
        lastShot = now
        if let shot = shoot(call) {
            shots += 1; missed = 0
            for tile in found {
                colours[tile.person, default: [:]].merge(borders(shot, nodes, tile)) { a, _ in a }
                if grid[tile.person] == nil { grid[tile.person] = cells(shot, nodes[tile.root].frame) }
            }
        } else { missed += 1; if missed == 3 { say("  Снимок окна не получается, дальше без цвета рамок.") } }
    }
    samples.append(Sample(time: now, marked: marked, settled: marked > -3 && now - changedAt >= settle, signs: withMotion, colours: colours, cells: grid))
    let spent = Date().timeIntervalSince(began) - now
    if spent < sampleStep { Thread.sleep(forTimeInterval: sampleStep - spent) }
}
restore()

// MARK: Report

var report: [String] = []
func line(_ s: String) { report.append(s); say(s) }
let usable = samples.filter(\.settled)
let half = (samples.last?.time ?? 0) / 2
let learn = usable.filter { $0.time < half }, check = usable.filter { $0.time >= half }
let all = scores(usable)
let best = scores(learn).first

line("\n=== ОТЧЁТ ===")
line("Звонок \(call.host), браузер \(call.browser), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
line("Элементов: сразу \(plainCount), с AXManualAccessibility \(manualCount), с AXEnhancedUserInterface \(enhancedCount)")
line("Замеров \(samples.count), годных \(usable.count), снимков окна \(shots), чтение страницы в среднем \(Int(readTimes.reduce(0, +) / Double(max(1, readTimes.count)) * 1000)) мс")
line("\nИмена на странице:")
let lastTiles = tiles(lastNodes, names)
for i in names.indices {
    let mine = lastTiles.filter { $0.person == i }
    line("  \(letter(i)): мест \(mine.count)" + mine.prefix(4).map { t in
        let n = lastNodes[t.name]
        return "; \(n.role), глубина от окна \(call.areaDepth + n.depth), классы [\(n.classes.joined(separator: " "))], плитка \(Int(lastNodes[t.root].frame.width))×\(Int(lastNodes[t.root].frame.height)), элементов \(t.members.count)"
    }.joined())
}
line("\nЧто связано с речью (доля замеров: когда человек говорит / когда нет):")
let strong = all.filter { $0.gain >= 0.3 }
if strong.isEmpty { line("  Ничего заметного в элементах страницы.") }
for s in strong.prefix(25) { line("  \(percent(s.whenSpeaking)) / \(percent(s.whenNot))  \(s.sign)") }

if let best, best.gain >= 0.3, !check.isEmpty {
    let speaking = check.filter { $0.marked >= 0 }, quiet = check.filter { $0.marked == -1 }
    let right = speaking.filter { detected($0, best) == $0.marked }.count
    let wrong = speaking.filter { let d = detected($0, best); return d >= 0 && d != $0.marked }.count
    line("\nПроверка: признак выбран по первой половине записи, проверен на второй.")
    line("  Признак: \(best.positive ? "есть" : "пропадает") \(best.sign)")
    line("  Говорящий угадан верно \(right) из \(speaking.count), неверно \(wrong), остальное — не определён.")
    line("  В тишине никого не назвал: \(quiet.filter { detected($0, best) == -1 }.count) из \(quiet.count).")
}

line("\nЦвет рамок плиток (среднее R,G,B: говорит / не говорит):")
var speakingColours: [String: [[Double]]] = [:], quietColours: [String: [[Double]]] = [:]
for s in usable { for (person, map) in s.colours { for (key, c) in map {
    let k = "\(letter(person)) \(key)"
    if s.marked == person { speakingColours[k, default: []].append(c) } else { quietColours[k, default: []].append(c) }
} } }
func mean(_ list: [[Double]]) -> [Double] { (0..<3).map { i in list.map { $0[i] }.reduce(0, +) / Double(list.count) } }
func distance(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).map { ($0 - $1) * ($0 - $1) }.reduce(0, +).squareRoot() }
var colourRows: [(Double, String)] = []
for (key, a) in speakingColours { if let b = quietColours[key], a.count >= 3, b.count >= 3 {
    let ma = mean(a), mb = mean(b), gap = distance(ma, mb)
    let noise = (a.map { distance($0, ma) } + b.map { distance($0, mb) }).reduce(0, +) / Double(a.count + b.count)
    let show = { (c: [Double]) in c.map { String(Int($0)) }.joined(separator: ",") }
    colourRows.append((gap / (noise + 3), "\(key): \(show(ma)) / \(show(mb)), разница \(Int(gap)), разброс \(Int(noise))"))
} }
let goodColours = colourRows.sorted { $0.0 > $1.0 }.prefix(12)
if goodColours.isEmpty { line("  Измерить не удалось: нет снимков или у плиток нет размеров.") }
for row in goodColours { line("  " + (row.0 >= 2 ? "ЗАМЕТНО  " : "слабо    ") + row.1) }

line("\nГде меняется картинка плитки (ряд 1–\(gridRows) сверху, столбец 1–\(gridColumns) слева):")
for person in names.indices {
    var speaking: [[[Double]]] = [], quiet: [[[Double]]] = [], movingSpeaking: [[Double]] = [], movingQuiet: [[Double]] = []
    var before: [[Double]]?
    for s in samples {
        guard let grid = s.cells[person] else { continue }
        let motion = before.map { old in zip(grid, old).map { distance($0, $1) } }
        before = grid
        guard s.settled else { continue }
        if s.marked == person { speaking.append(grid); if let motion { movingSpeaking.append(motion) } }
        else { quiet.append(grid); if let motion { movingQuiet.append(motion) } }
    }
    guard speaking.count >= 3, quiet.count >= 3, movingSpeaking.count >= 3, movingQuiet.count >= 3 else {
        line("  \(letter(person)): мало снимков (говорит \(speaking.count), не говорит \(quiet.count))")
        continue
    }
    var rows: [(Double, String)] = []
    for cell in 0..<(gridRows * gridColumns) {
        let gap = distance(mean(speaking.map { $0[cell] }), mean(quiet.map { $0[cell] }))
        let a = movingSpeaking.map { $0[cell] }.reduce(0, +) / Double(movingSpeaking.count)
        let b = movingQuiet.map { $0[cell] }.reduce(0, +) / Double(movingQuiet.count)
        let place = "ряд \(cell / gridColumns + 1), столбец \(cell % gridColumns + 1)"
        rows.append((max(gap, abs(a - b)), "\(place): цвет изменился на \(Int(gap)), движение \(String(format: "%.1f", a)) / \(String(format: "%.1f", b))"))
    }
    line("  \(letter(person)) (снимков: говорит \(speaking.count), не говорит \(quiet.count); движение: говорит / не говорит)")
    for row in rows.sorted(by: { $0.0 > $1.0 }).prefix(6) { line("    " + row.1) }
}

line("\nУстройство плиток:")
for tile in lastTiles.prefix(4) {
    let origin = lastNodes[tile.root].frame
    line("  Плитка \(letter(tile.person)):")
    for i in tile.members.prefix(60) {
        let n = lastNodes[i]
        let place = "\(Int(n.frame.minX - origin.minX)),\(Int(n.frame.minY - origin.minY)) \(Int(n.frame.width))×\(Int(n.frame.height))"
        let content = [n.label, n.value].filter { !$0.isEmpty }.map { mask($0, names).prefix(60) }.joined(separator: " | ")
        line("    \(n.depth - lastNodes[tile.root].depth) \(n.role) [\(n.classes.joined(separator: " "))] \(place) \(content)")
    }
}
line("\nПуть от страницы до плитки:")
for tile in lastTiles.prefix(4) {
    var path: [String] = [], i = lastNodes[tile.root].parent
    while i >= 0 { path.append("\(lastNodes[i].role)[\(lastNodes[i].classes.prefix(2).joined(separator: " "))]"); i = lastNodes[i].parent }
    line("  \(letter(tile.person)): " + path.reversed().joined(separator: " > "))
}

line("\nКнопки на странице:")
for n in lastNodes where ["AXButton", "AXPopUpButton", "AXCheckBox", "AXMenuButton"].contains(n.role) && !n.label.isEmpty {
    line("  \(n.role), глубина от окна \(call.areaDepth + n.depth): \(mask(n.label, names).prefix(90))")
}

let stamp = Int(began.timeIntervalSince1970), base = NSHomeDirectory() + "/vks-look-\(hosts[call.host] ?? "call")-\(stamp)"
let who = { (i: Int) in i >= 0 ? letter(i) : (i == -1 ? "-" : "?") }
let clock = ISO8601DateFormatter()
var csv = "time,seconds,marked,detected\n"
let final = all.first.flatMap { $0.gain >= 0.3 ? $0 : nil }
for s in samples { csv += "\(clock.string(from: began.addingTimeInterval(s.time))),\(String(format: "%.1f", s.time)),\(who(s.marked)),\(final.map { who(detected(s, $0)) } ?? "?")\n" }
do {
    try (report.joined(separator: "\n") + "\n").write(toFile: base + ".txt", atomically: true, encoding: .utf8)
    try csv.write(toFile: base + ".csv", atomically: true, encoding: .utf8)
    say("\nОтчёт: \(base).txt\nКто когда говорил: \(base).csv")
    say("Вписанные имена в файлах заменены буквами. Перед отправкой просмотри отчёт: там могут быть имена тех, кого ты не вписала.")
} catch { say("Не удалось сохранить файлы: \(error.localizedDescription)") }

enum Glue {
    /// Do not wait: only check whether a key has been pressed.
    static func poll(_ p: inout pollfd) -> Int32 {
        #if canImport(Darwin)
        return Darwin.poll(&p, 1, 0)
        #else
        return Glibc.poll(&p, 1, 0)
        #endif
    }
}
