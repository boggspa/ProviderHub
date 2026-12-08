import XCTest
@testable import ProviderHubRemote

/// Ported from TaskWraith's DigitOdometer.test.ts. The model cases match it
/// one for one; the React markup cases become label cases, since the view's
/// spoken text is the only part of the markup that carries behaviour.
final class DigitOdometerModelTests: XCTestCase {
    private typealias Model = DigitOdometerModel

    // MARK: digitSlotsForValue → slots(for:)

    func testReturnsASingleZeroSlotForZero() {
        XCTAssertEqual(Model.slots(for: 0), [0])
    }

    func testSplitsMultiDigitPositiveValuesIntoDigitSlots() {
        XCTAssertEqual(Model.slots(for: 7), [7])
        XCTAssertEqual(Model.slots(for: 46), [4, 6])
        XCTAssertEqual(Model.slots(for: 100), [1, 0, 0])
        XCTAssertEqual(Model.slots(for: 2025), [2, 0, 2, 5])
    }

    func testTreatsNegativeValuesByAbsoluteMagnitude() {
        XCTAssertEqual(Model.slots(for: -23), [2, 3])
        XCTAssertEqual(Model.slots(for: -1), [1])
    }

    func testTruncatesFractionalValuesToTheirIntegerPart() {
        XCTAssertEqual(Model.slots(for: 3.7), [3])
        XCTAssertEqual(Model.slots(for: 12.49), [1, 2])
    }

    func testTreatsNonFiniteValuesAsZero() {
        XCTAssertEqual(Model.slots(for: .infinity), [0])
        XCTAssertEqual(Model.slots(for: -.infinity), [0])
        XCTAssertEqual(Model.slots(for: .nan), [0])
    }

    func testDoesNotPadWithLeadingZeros() {
        // String(46) is "46", not "046": pin that we don't accidentally pad.
        XCTAssertEqual(Model.slots(for: 46).count, 2)
        XCTAssertEqual(Model.slots(for: 5).count, 1)
    }

    func testHandlesLargeNumbers() {
        XCTAssertEqual(Model.slots(for: 123_456_789), [1, 2, 3, 4, 5, 6, 7, 8, 9])
    }

    func testMinimumDigitsPadsWithLeadingZeros() {
        // The decimal path renders at least decimalPlaces + 1 slots.
        XCTAssertEqual(Model.slots(for: 5, minimumDigits: 3), [0, 0, 5])
        XCTAssertEqual(Model.slots(for: 2851, minimumDigits: 2), [2, 8, 5, 1])
    }

    // MARK: digitRollFrame

    func testMovesOneFrameThroughCarryAndBorrowBoundaries() {
        XCTAssertEqual(
            Model.rollFrame(previous: 9, next: 0, direction: .up),
            DigitRollFrame(cells: [9, 0], startIndex: 0, targetIndex: 1))
        XCTAssertEqual(
            Model.rollFrame(previous: 0, next: 9, direction: .down),
            DigitRollFrame(cells: [9, 0], startIndex: 1, targetIndex: 0))
    }

    func testRendersSkippedUpdatesWithoutTakingTheOppositeDirection() {
        XCTAssertEqual(Model.rollFrame(previous: 5, next: 8, direction: .up).cells, [5, 6, 7, 8])
        XCTAssertEqual(Model.rollFrame(previous: 8, next: 5, direction: .down).cells, [5, 6, 7, 8])
    }

    func testSteadyOrEqualDigitsRenderOneCell() {
        XCTAssertEqual(
            Model.rollFrame(previous: 4, next: 4, direction: .up),
            DigitRollFrame(cells: [4], startIndex: 0, targetIndex: 0))
        XCTAssertEqual(
            Model.rollFrame(previous: 4, next: 7, direction: .steady),
            DigitRollFrame(cells: [7], startIndex: 0, targetIndex: 0))
    }

    // MARK: digitFromRight

    func testReadsPreviousDigitsByRightSidePlaceValue() {
        XCTAssertEqual(Model.digitFromRight([9], place: 0), 9)
        XCTAssertNil(Model.digitFromRight([9], place: 1))
        XCTAssertEqual(Model.digitFromRight([1, 0, 0], place: 0), 0)
        XCTAssertEqual(Model.digitFromRight([1, 0, 0], place: 2), 1)
    }

    // MARK: digitRollDirection

    func testDerivesWholeValueRollDirectionDeterministically() {
        XCTAssertEqual(Model.rollDirection(previous: 46, next: 47), .up)
        XCTAssertEqual(Model.rollDirection(previous: 20, next: 19), .down)
        XCTAssertEqual(Model.rollDirection(previous: 7, next: 7), .steady)
    }

    func testNonFiniteValuesAreSteady() {
        XCTAssertEqual(Model.rollDirection(previous: .nan, next: 3), .steady)
        XCTAssertEqual(Model.rollDirection(previous: 3, next: .infinity), .steady)
    }

    // MARK: digitSlotTransitions

    func testKeepsPlaceValueSlotsStableWhenANewLeadingDigitAppears() {
        XCTAssertEqual(Model.slotTransitions(previous: 9, next: 10), [
            DigitSlotTransition(place: 1, digit: 1, previousDigit: 1),
            DigitSlotTransition(place: 0, digit: 0, previousDigit: 9),
        ])
        XCTAssertEqual(Model.slotTransitions(previous: 99, next: 100), [
            DigitSlotTransition(place: 2, digit: 1, previousDigit: 1),
            DigitSlotTransition(place: 1, digit: 0, previousDigit: 9),
            DigitSlotTransition(place: 0, digit: 0, previousDigit: 9),
        ])
    }

    func testUsesTheRightmostLivePlaceWhenALeadingDigitDisappears() {
        XCTAssertEqual(Model.slotTransitions(previous: 10, next: 9), [
            DigitSlotTransition(place: 0, digit: 9, previousDigit: 0),
        ])
    }

    func testMapsCarryUpdatesToEachDigitPlaceIndependently() {
        XCTAssertEqual(Model.slotTransitions(previous: 19, next: 20), [
            DigitSlotTransition(place: 1, digit: 2, previousDigit: 1),
            DigitSlotTransition(place: 0, digit: 0, previousDigit: 9),
        ])
    }

    func testUsesAbsoluteMagnitudeForNegativeValues() {
        XCTAssertEqual(Model.slotTransitions(previous: -9, next: -10), [
            DigitSlotTransition(place: 1, digit: 1, previousDigit: 1),
            DigitSlotTransition(place: 0, digit: 0, previousDigit: 9),
        ])
    }

    // MARK: label (the markup cases)

    func testSpokenValueCarriesThePlusSignAndDigits() {
        XCTAssertEqual(Model.label(value: 47, sign: "+"), "+47")
        XCTAssertEqual(Model.label(value: 0, sign: "+"), "+0")
    }

    func testNegativeValuesGetAMinusSignWhenNoSignIsGiven() {
        XCTAssertEqual(Model.label(value: -23, sign: nil), "-23")
    }

    func testAnExplicitSignWinsOverTheNegativeDefault() {
        XCTAssertEqual(Model.label(value: -23, sign: "−"), "−23")
    }

    func testNoSignWhenNothingIsGivenForAPositiveValue() {
        XCTAssertEqual(Model.label(value: 12, sign: nil), "12")
    }
}
