import Foundation

// Pure model behind `DigitOdometer`: which digits a value shows, and how each
// place rolls when it changes. A port of TaskWraith's `DigitOdometerModel.ts`
// (src/renderer/src/components/DigitOdometerModel.ts). The tests in
// DigitOdometerModelTests mirror DigitOdometer.test.ts case for case, so a
// change to the carry or roll rules has to land on both sides.

enum DigitRollDirection: Equatable {
    case up, down, steady
}

struct DigitRollFrame: Equatable {
    /// Digits stacked top to bottom, in the order the wheel passes them.
    var cells: [Int]
    var startIndex: Int
    var targetIndex: Int
}

struct DigitSlotTransition: Equatable {
    var place: Int
    var digit: Int
    var previousDigit: Int
}

enum DigitOdometerModel {
    /// Digit slots for a value, most significant first. Negative values use
    /// their magnitude (the sign is drawn separately), fractions truncate
    /// toward zero, and non-finite values count as 0.
    static func slots(for value: Double, minimumDigits: Int = 1) -> [Int] {
        let whole = (value.isFinite ? value : 0).rounded(.towardZero).magnitude
        let parsed = String(format: "%.0f", whole).compactMap(\.wholeNumberValue)
        let safeMinimum = max(1, minimumDigits)
        guard parsed.count < safeMinimum else { return parsed }
        return Array(repeating: 0, count: safeMinimum - parsed.count) + parsed
    }

    static func rollDirection(previous: Double, next: Double) -> DigitRollDirection {
        guard previous.isFinite, next.isFinite, previous != next else { return .steady }
        return next > previous ? .up : .down
    }

    /// The digit at a right-side place (0 = ones), or nil past the left edge.
    static func digitFromRight(_ digits: [Int], place: Int) -> Int? {
        let index = digits.count - 1 - place
        return index >= 0 ? digits[index] : nil
    }

    /// One transition per live place. Places are counted from the right, so a
    /// new leading digit (9 → 10) keeps the ones and tens wheels where they were.
    static func slotTransitions(previous: Double, next: Double, minimumDigits: Int = 1) -> [DigitSlotTransition] {
        let digits = slots(for: next, minimumDigits: minimumDigits)
        let previousDigits = slots(for: previous, minimumDigits: minimumDigits)
        return digits.enumerated().map { index, digit in
            let place = digits.count - 1 - index
            return DigitSlotTransition(
                place: place,
                digit: digit,
                previousDigit: digitFromRight(previousDigits, place: place) ?? digit)
        }
    }

    /// The short strip a single place scrolls through. Going up it runs
    /// previous → next; going down it is reversed, so the wheel always travels
    /// in the direction the whole number moved. A carry such as 9 → 0 rolls
    /// two cells, not the full 0–9 strip.
    static func rollFrame(previous: Int, next: Int, direction: DigitRollDirection) -> DigitRollFrame {
        if direction == .steady || previous == next {
            return DigitRollFrame(cells: [next], startIndex: 0, targetIndex: 0)
        }

        let step = direction == .up ? 1 : -1
        var cells = [previous]
        var cursor = previous
        var guardCount = 0
        while guardCount < 10, cursor != next {
            cursor = (cursor + step + 10) % 10
            cells.append(cursor)
            guardCount += 1
        }

        if direction == .up {
            return DigitRollFrame(cells: cells, startIndex: 0, targetIndex: cells.count - 1)
        }
        return DigitRollFrame(cells: Array(cells.reversed()), startIndex: cells.count - 1, targetIndex: 0)
    }

    /// The spoken value, e.g. "+47" or "-23". An explicit sign wins; otherwise
    /// a negative value gets "-".
    static func label(value: Double, sign: String?) -> String {
        let whole = value.isFinite ? value.rounded(.towardZero) : 0
        let effectiveSign = sign ?? (whole < 0 ? "-" : nil)
        return (effectiveSign ?? "") + slots(for: whole).map(String.init).joined()
    }
}
