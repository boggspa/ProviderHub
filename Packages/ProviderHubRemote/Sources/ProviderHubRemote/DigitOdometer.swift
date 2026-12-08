import SwiftUI

/// A per-digit rolling counter: the Swift port of TaskWraith's `DigitOdometer`
/// (src/renderer/src/components/DigitOdometer.tsx). Each place is a one-line
/// clipped column that holds only the frames its change needs, so 29 → 30
/// rolls the ones place 9 → 0. Timing matches the desktop: 430 ms on the house
/// decel curve, with each place delayed 18 ms × place (capped at place 6).
/// Reduce Motion snaps straight to the new value.
struct DigitOdometer: View {
    var value: Int
    /// "+" or "−" drawn before the digits. Nil falls back to "-" for a
    /// negative value, as the desktop does.
    var sign: String?
    var size: CGFloat = 11
    var weight: Font.Weight = .regular
    var color: Color = .primary

    @State private var roll: Roll

    /// The value shown before and now. Every change bumps `generation`, which
    /// restarts each place's roll from the frame that change needs.
    private struct Roll: Equatable {
        var from: Double
        var to: Double
        var generation: Int
    }

    init(value: Int, sign: String? = nil, size: CGFloat = 11, weight: Font.Weight = .regular, color: Color = .primary) {
        self.value = value
        self.sign = sign
        self.size = size
        self.weight = weight
        self.color = color
        _roll = State(initialValue: Roll(from: Double(value), to: Double(value), generation: 0))
    }

    private var effectiveSign: String? {
        sign ?? (value < 0 ? "-" : nil)
    }

    var body: some View {
        let transitions = DigitOdometerModel.slotTransitions(previous: roll.from, next: roll.to)
        let direction = DigitOdometerModel.rollDirection(previous: roll.from, next: roll.to)

        HStack(spacing: 0) {
            if let effectiveSign {
                Text(effectiveSign)
            }
            ForEach(transitions, id: \.place) { transition in
                DigitSlot(
                    frame: DigitOdometerModel.rollFrame(
                        previous: transition.previousDigit,
                        next: transition.digit,
                        direction: direction),
                    delay: Double(min(transition.place, 6)) * 0.018,
                    size: size)
                    .id(roll.generation)
            }
        }
        .font(.system(size: size, weight: weight, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(color)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DigitOdometerModel.label(value: Double(value), sign: sign))
        .onChange(of: value) { _, newValue in
            roll = Roll(from: roll.to, to: Double(newValue), generation: roll.generation + 1)
        }
    }
}

/// One place. Starts on the frame's start cell and, when the frame is rolling,
/// animates to its target cell. Keyed by generation at the call site, so each
/// change mounts a fresh slot and the animation replays.
private struct DigitSlot: View {
    let frame: DigitRollFrame
    let delay: Double
    let size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position: Int

    init(frame: DigitRollFrame, delay: Double, size: CGFloat) {
        self.frame = frame
        self.delay = delay
        self.size = size
        _position = State(initialValue: frame.startIndex)
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(frame.cells.enumerated()), id: \.offset) { _, digit in
                Text("\(digit)").frame(height: size)
            }
        }
        .offset(y: -CGFloat(position) * size)
        .frame(height: size, alignment: .top)
        .clipped()
        .onAppear {
            guard frame.startIndex != frame.targetIndex else { return }
            guard !reduceMotion else {
                position = frame.targetIndex
                return
            }
            withAnimation(.timingCurve(0.22, 0.61, 0.36, 1, duration: 0.43).delay(delay)) {
                position = frame.targetIndex
            }
        }
    }
}
