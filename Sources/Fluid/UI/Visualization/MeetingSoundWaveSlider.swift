import SwiftUI

/// The sound of a recording with a line at the moment being heard. The line goes where the finger or the pointer is.
struct MeetingSoundWaveSlider: View {
    static let height: CGFloat = 44
    /// XCUITest touches nothing while something moves, and this line moves as long as the sound plays.
    private static let isStill = ProcessInfo.processInfo.environment["PICHI_UI_STILL_LIGHT"] == "1"

    let wave: MeetingSoundWave?
    /// What plays now, or where the line is held.
    let position: Double
    let duration: Double
    let isPlaying: Bool
    let label: String
    let value: String
    /// The place under the finger, and nil once it is let go.
    let hold: (Double?) -> Void
    let seek: (Double) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Also ends when the system takes the touch away, as a call does.
    @GestureState private var isHeld = false

    var body: some View {
        GeometryReader { geometry in
            let line = MeetingSoundWaveLine(width: geometry.size.width, duration: self.duration)
            let place = line.place(of: self.position)
            ZStack(alignment: .leading) {
                MeetingSoundWaveBars(wave: self.wave, width: geometry.size.width)
                    .foregroundStyle(self.theme.palette.accent.opacity(0.36))
                MeetingSoundWaveBars(wave: self.wave, width: geometry.size.width)
                    .foregroundStyle(self.theme.palette.accent)
                    .mask(alignment: .leading) { Rectangle().frame(width: place) }
                self.stick.offset(x: place - MeetingSoundWaveLine.inset)
            }
            .animation(self.motion, value: self.position)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating(self.$isHeld) { _, isHeld, _ in isHeld = true }
                .onChanged { touch in self.hold(line.seconds(at: touch.location.x)) }
                .onEnded { touch in
                    self.hold(nil)
                    self.seek(line.seconds(at: touch.location.x))
                })
        }
        .onChange(of: self.isHeld) { _, isHeld in
            if !isHeld { self.hold(nil) }
        }
        .frame(height: Self.height)
        .opacity(self.isEnabled ? 1 : 0.5)
        .focusable(self.isEnabled, interactions: .activate)
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            self.seek(MeetingSoundWaveLine.seconds(self.position, isBack: press.key == .leftArrow, of: self.duration))
            return .handled
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { self.position }, set: self.seek), in: 0...max(self.duration, 0.01))
                .accessibilityLabel(self.label)
                .accessibilityValue(self.value)
        }
    }

    private var stick: some View {
        VStack(spacing: -1) {
            Circle().frame(width: 8, height: 8)
            Capsule().frame(width: 2)
        }
        .frame(width: MeetingSoundWaveLine.inset * 2, height: Self.height)
        .foregroundStyle(self.theme.palette.accent)
        .shadow(color: self.theme.palette.accent.opacity(self.isHeld ? 0.6 : 0.3), radius: self.isHeld ? 6 : 3)
        .scaleEffect(x: self.isHeld ? 1.4 : 1, y: 1)
        .animation(self.reduceMotion ? nil : .snappy(duration: 0.2), value: self.isHeld)
    }

    /// The clock comes five times a second and the line glides between. In the hand it is where the hand is.
    private var motion: Animation? {
        guard !Self.isStill, !self.reduceMotion, !self.isHeld else { return nil }
        return self.isPlaying ? .linear(duration: 0.2) : .snappy(duration: 0.25)
    }
}

/// Where a moment stands on the picture.
nonisolated struct MeetingSoundWaveLine: Equatable {
    /// Room for the line at the very beginning and end.
    static let inset: CGFloat = 5
    let width: CGFloat
    let duration: Double

    func place(of seconds: Double) -> CGFloat {
        guard self.duration > 0, seconds.isFinite else { return Self.inset }
        return Self.inset + max(0, self.width - 2 * Self.inset) * min(1, max(0, seconds / self.duration))
    }

    /// An arrow key goes as far as the buttons beside the picture.
    static func seconds(_ seconds: Double, isBack: Bool, of duration: Double) -> Double {
        min(duration, max(0, seconds + (isBack ? -5 : 5)))
    }

    func seconds(at place: CGFloat) -> Double {
        guard self.width > 2 * Self.inset else { return 0 }
        return self.duration * min(1, max(0, (place - Self.inset) / (self.width - 2 * Self.inset)))
    }
}

/// Only a new sound or width draws the bars again, not the clock.
private struct MeetingSoundWaveBars: View {
    let wave: MeetingSoundWave?
    let width: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let room = max(0, self.width - 2 * MeetingSoundWaveLine.inset)
        let count = max(1, Int((room + MeetingSoundWaveShape.gap) / (MeetingSoundWaveShape.bar + MeetingSoundWaveShape.gap)))
        let heights = self.wave?.bars(count) ?? Array(repeating: 0, count: count)
        MeetingSoundWaveShape(heights: .init(values: heights))
            .padding(.horizontal, MeetingSoundWaveLine.inset)
            .animation(self.reduceMotion ? nil : .easeOut(duration: 0.35), value: heights)
    }
}

private nonisolated struct MeetingSoundWaveShape: Shape {
    static let bar: CGFloat = 3, gap: CGFloat = 2

    /// The bars grow to their new heights while the sound is still being read.
    struct Heights: VectorArithmetic {
        var values: [Float]
        static var zero: Self { .init(values: []) }
        static func + (left: Self, right: Self) -> Self { self.join(left, right, +) }
        static func - (left: Self, right: Self) -> Self { self.join(left, right, -) }
        mutating func scale(by factor: Double) { self.values = self.values.map { $0 * Float(factor) } }
        var magnitudeSquared: Double { self.values.reduce(0) { $0 + Double($1 * $1) } }

        private static func join(_ left: Self, _ right: Self, _ sum: (Float, Float) -> Float) -> Self {
            .init(values: (0..<max(left.values.count, right.values.count)).map { index in
                sum(index < left.values.count ? left.values[index] : 0, index < right.values.count ? right.values[index] : 0)
            })
        }
    }

    var heights: Heights
    var animatableData: Heights { get { self.heights } set { self.heights = newValue } }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !self.heights.values.isEmpty else { return path }
        let step = (rect.width + Self.gap) / CGFloat(self.heights.values.count), width = max(1, step - Self.gap)
        for (index, value) in self.heights.values.enumerated() {
            let height = max(width, rect.height * 0.86 * CGFloat(min(1, max(0, value))))
            path.addRoundedRect(in: CGRect(x: rect.minX + CGFloat(index) * step, y: rect.midY - height / 2, width: width, height: height),
                                cornerSize: CGSize(width: width / 2, height: width / 2))
        }
        return path
    }
}
