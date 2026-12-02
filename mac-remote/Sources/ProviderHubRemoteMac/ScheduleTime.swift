import Foundation

// The Send later times of ChatSharedTime.swift, which lives in the iOS
// companion's SwiftUI package and the Mac app's sources, neither of which this
// app can import. The enum below is that file's, character for character;
// ScheduleTimeTests compares the two, so a change to one fails until the other
// has it too. It belongs in ProviderHubRemoteCore.

/// The composer's other picker, Send later, as both shells word it: a
/// scheduled message's time in the user's locale and time zone, short
/// ("18:00", "Tomorrow 09:00", "Tue 9 Dec 09:00", with the year once it is
/// half a year off), and the quick choices with the time each gives.
enum ChatScheduleTime {
    static func label(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = DateFormatter()
        time.calendar = calendar; time.timeZone = calendar.timeZone; time.locale = calendar.locale ?? .current
        time.dateStyle = .none; time.timeStyle = .short
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        if days == 0 { return time.string(from: date) }
        if abs(days) == 1 {
            let named = RelativeDateTimeFormatter()
            named.calendar = calendar; named.locale = time.locale
            named.dateTimeStyle = .named; named.formattingContext = .beginningOfSentence
            return named.localizedString(from: DateComponents(day: days)) + " " + time.string(from: date)
        }
        let day = DateFormatter()
        day.calendar = calendar; day.timeZone = calendar.timeZone; day.locale = time.locale
        day.setLocalizedDateFormatFromTemplate(abs(date.timeIntervalSince(now)) > 182 * 86_400 ? "EEEdMMMy" : "EEEdMMM")
        return day.string(from: date) + " " + time.string(from: date)
    }

    /// A delivered message's meta line: when it was due, and when it went if
    /// that was later (the Mac was asleep, or Provider Hub was quit).
    static func delivered(_ due: Double, sent: Double?) -> String {
        let text = "Scheduled " + label(Date(timeIntervalSince1970: due))
        guard let sent, sent - due > 60 else { return text }
        return text + " · sent " + label(Date(timeIntervalSince1970: sent))
    }

    /// In 30 minutes and in an hour from this minute, this evening at 18:00
    /// while that is more than an hour off, and tomorrow at 09:00.
    static func choices(now: Date = Date(), calendar: Calendar = .current) -> [(title: String, date: Date)] {
        let minute = calendar.dateInterval(of: .minute, for: now)?.start ?? now
        var choices = [("In 30 minutes", minute.addingTimeInterval(30 * 60)), ("In 1 hour", minute.addingTimeInterval(60 * 60))]
        if let evening = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: now), evening.timeIntervalSince(now) > 60 * 60 {
            choices.append(("This evening", evening))
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)),
           let morning = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) {
            choices.append(("Tomorrow morning", morning))
        }
        return choices
    }
}
