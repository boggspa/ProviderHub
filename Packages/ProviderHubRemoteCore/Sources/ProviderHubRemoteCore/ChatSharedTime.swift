import Foundation

// Times as the chat surfaces write them, on the Mac, the iOS companion and the
// Mac remote alike: a chat's age in the rail and the chat list, and a
// scheduled message's time. The Mac app compiles this file through the
// Source/ChatSharedTime.swift symlink.

/// A chat's age as the rail writes it: now, 5m, 1h, 3d, 2w, then the day and
/// month, and the month and year once the day alone would be ambiguous.
public enum ChatRailTime {
    private static let timestamp = ISO8601DateFormatter()
    private static let fractionalTimestamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static func calendar(_ template: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter
    }
    private static let day = calendar("dMMM"), month = calendar("MMMyyyy")

    public static func short(_ stamp: String, now: Date = Date()) -> String? {
        (timestamp.date(from: stamp) ?? fractionalTimestamp.date(from: stamp)).map { short($0, now: now) }
    }
    public static func short(_ date: Date, now: Date = Date()) -> String {
        // A working chat saves every few seconds, and a save can land a
        // moment ahead of this clock; both read as now rather than jitter.
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "now" }
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 24 * 60 { return "\(minutes / 60)h" }
        let days = minutes / (24 * 60)
        if days < 7 { return "\(days)d" }
        if days < 30 { return "\(days / 7)w" }
        return (days < 335 ? day : month).string(from: date)
    }
}

/// The composer's other picker, Send later, as both shells word it: a
/// scheduled message's time in the user's locale and time zone, short
/// ("18:00", "Tomorrow 09:00", "Tue 9 Dec 09:00", with the year once it is
/// half a year off), and the quick choices with the time each gives.
public enum ChatScheduleTime {
    public static func label(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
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
    public static func delivered(_ due: Double, sent: Double?) -> String {
        let text = "Scheduled " + label(Date(timeIntervalSince1970: due))
        guard let sent, sent - due > 60 else { return text }
        return text + " · sent " + label(Date(timeIntervalSince1970: sent))
    }

    /// In 30 minutes and in an hour from this minute, this evening at 18:00
    /// while that is more than an hour off, and tomorrow at 09:00.
    public static func choices(now: Date = Date(), calendar: Calendar = .current) -> [(title: String, date: Date)] {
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
