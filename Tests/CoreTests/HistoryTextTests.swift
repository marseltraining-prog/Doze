import Core
import Foundation
import Testing

private let historyCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "ru_RU")
    calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
    return calendar
}()

private func historyDate(
    _ year: Int,
    _ month: Int,
    _ day: Int,
    _ hour: Int,
    _ minute: Int = 0
) -> Date {
    historyCalendar.date(
        from: DateComponents(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        )
    )!
}

@Suite("Сведения до запуска")
struct HistoryTextTests {
    @Test("Запуск сегодня показывает только время")
    func launchedToday() {
        let now = historyDate(2026, 12, 26, 12, 5)
        let launched = historyDate(2026, 12, 26, 9, 0)

        #expect(
            HistoryText.launch(launched, at: now, calendar: historyCalendar)
                == "Запущено в 09:00"
        )
    }

    @Test("Запуск вчера и раньше дополняется датой")
    func launchedEarlier() {
        let now = historyDate(2026, 12, 26, 12, 5)

        #expect(
            HistoryText.launch(
                historyDate(2026, 12, 25, 9, 0),
                at: now,
                calendar: historyCalendar
            ) == "Запущено вчера в 09:00"
        )
        #expect(
            HistoryText.launch(
                historyDate(2026, 12, 24, 9, 0),
                at: now,
                calendar: historyCalendar
            ) == "Запущено 24.12 в 09:00"
        )
        #expect(
            HistoryText.launch(
                historyDate(2026, 1, 5, 7, 5),
                at: now,
                calendar: historyCalendar
            ) == "Запущено 05.01 в 07:05"
        )
        #expect(
            HistoryText.launch(
                historyDate(2025, 12, 30, 23, 55),
                at: now,
                calendar: historyCalendar
            ) == "Запущено 30.12.2025 в 23:55"
        )
    }

    @Test("Уход сегодня пишется «Уходил», а вчера и раньше — «Был активен» с датой")
    func departureEarlier() {
        let now = historyDate(2026, 12, 26, 12, 5)

        #expect(
            HistoryText.departure(
                historyDate(2026, 12, 26, 9, 0),
                at: now,
                calendar: historyCalendar
            ) == "Уходил в 09:00"
        )
        #expect(
            HistoryText.departure(
                historyDate(2026, 12, 25, 9, 0),
                at: now,
                calendar: historyCalendar
            ) == "Был активен вчера в 09:00"
        )
        #expect(
            HistoryText.departure(
                historyDate(2026, 12, 24, 9, 0),
                at: now,
                calendar: historyCalendar
            ) == "Был активен 24.12 в 09:00"
        )
        #expect(
            HistoryText.departure(
                historyDate(2025, 12, 30, 23, 55),
                at: now,
                calendar: historyCalendar
            ) == "Был активен 30.12.2025 в 23:55"
        )
    }

    @Test("Граница суток и года: сегодня, вчера и дата с годом")
    func dayAndYearBoundaries() {
        let newYear = historyDate(2026, 1, 1, 0, 5)
        let lastYear = historyDate(2025, 12, 31, 23, 55)
        let twoDaysAgo = historyDate(2025, 12, 30, 23, 55)

        #expect(
            HistoryText.launch(lastYear, at: newYear, calendar: historyCalendar)
                == "Запущено вчера в 23:55"
        )
        #expect(
            HistoryText.launch(twoDaysAgo, at: newYear, calendar: historyCalendar)
                == "Запущено 30.12.2025 в 23:55"
        )
        #expect(
            HistoryText.departure(lastYear, at: newYear, calendar: historyCalendar)
                == "Был активен вчера в 23:55"
        )
        #expect(
            HistoryText.departure(twoDaysAgo, at: newYear, calendar: historyCalendar)
                == "Был активен 30.12.2025 в 23:55"
        )

        let justAfterMidnight = historyDate(2026, 12, 26, 0, 5)
        #expect(
            HistoryText.launch(
                historyDate(2026, 12, 25, 23, 55),
                at: justAfterMidnight,
                calendar: historyCalendar
            ) == "Запущено вчера в 23:55"
        )
        #expect(
            HistoryText.launch(
                historyDate(2026, 12, 26, 0, 0),
                at: justAfterMidnight,
                calendar: historyCalendar
            ) == "Запущено в 00:00"
        )
        #expect(
            HistoryText.departure(
                historyDate(2026, 12, 25, 23, 55),
                at: justAfterMidnight,
                calendar: historyCalendar
            ) == "Был активен вчера в 23:55"
        )
    }

    @Test("Время считается в переданном календаре, а не в системном поясе")
    func usesPassedCalendar() {
        var utc = Calendar(identifier: .gregorian)
        utc.locale = Locale(identifier: "ru_RU")
        utc.timeZone = TimeZone(secondsFromGMT: 0)!

        let launched = historyDate(2026, 12, 26, 9, 0)
        let now = historyDate(2026, 12, 26, 12, 5)

        #expect(
            HistoryText.launch(launched, at: now, calendar: historyCalendar)
                == "Запущено в 09:00"
        )
        #expect(
            HistoryText.launch(launched, at: now, calendar: utc)
                == "Запущено в 06:00"
        )
        #expect(
            HistoryText.launchHelp(launched, calendar: utc)
                .contains("26.12.2026 в 06:00")
        )
    }

    @Test("Подсказка о запуске объясняет возможный пробел и что это не точный простой")
    func launchHelpExplainsGap() {
        let launched = historyDate(2026, 12, 26, 9, 0)
        let help = HistoryText.launchHelp(launched, calendar: historyCalendar)

        #expect(help.contains("26.12.2026 в 09:00"))
        #expect(help.contains("Возможный пробел"))
        #expect(help.contains("приложение могло быть активно"))
        #expect(help.contains("не менее"))
        #expect(help.contains("не точный простой"))
        #expect(help.contains("Время запуска не считается простоем"))
        #expect(help.contains("в порог не входит"))
    }

    @Test("Подсказка об уходе называет последнюю отметку, возможный пробел и нижнюю границу")
    func departureHelpExplainsGap() {
        let departure = historyDate(2026, 12, 25, 9, 0)
        let help = HistoryText.departureHelp(departure, calendar: historyCalendar)

        #expect(help.contains("Последняя наблюдавшаяся отметка"))
        #expect(help.contains("25.12.2026 в 09:00"))
        #expect(help.contains("возможен пробел"))
        #expect(help.contains("снова стать активным"))
        #expect(help.contains("не менее"))
        #expect(help.contains("не точный простой"))
    }

    @Test("Восстановленная оценка показывается через duration, а не как нижняя граница")
    func estimatedIdleFormatting() {
        #expect(
            HistoryText.idleDescription(
                minutes: 0,
                isLowerBound: true,
                estimatedMinutes: 435
            ) == "≈ 7 ч 15 мин"
        )
        #expect(
            HistoryText.idleDescription(
                minutes: 7,
                isLowerBound: false,
                estimatedMinutes: 60
            ) == "≈ 1 ч"
        )
        #expect(
            HistoryText.idleDescription(
                minutes: 435,
                isLowerBound: false,
                estimatedMinutes: 0
            ) == "≈ 0 мин"
        )
        #expect(
            HistoryText.idleDescription(
                minutes: 0,
                isLowerBound: true,
                estimatedMinutes: -15
            ) == "≈ 0 мин"
        )
    }

    @Test("Без восстановленной оценки формат строки остаётся прежним")
    func nonRestoredIdleFormatting() {
        #expect(
            HistoryText.idleDescription(
                minutes: 0,
                isLowerBound: true,
                estimatedMinutes: nil
            ) == "не менее 0 мин"
        )
        #expect(
            HistoryText.idleDescription(
                minutes: 435,
                isLowerBound: true,
                estimatedMinutes: nil
            ) == "не менее 7 ч 15 мин"
        )
        #expect(
            HistoryText.idleDescription(
                minutes: 435,
                isLowerBound: false,
                estimatedMinutes: nil
            ) == "7 ч 15 мин"
        )
    }

    @Test("Подсказка о восстановленной оценке отделяет её от подтверждённого простоя")
    func estimatedIdleHelpExplainsThreshold() {
        let help = HistoryText.estimatedIdleHelp()

        #expect(help.contains("После перезапуска"))
        #expect(help.contains("сохранённой отметки"))
        #expect(help.contains("не подтверждённый простой"))
        #expect(help.contains("В порог идёт только подтверждённый простой"))
        #expect(!help.contains("не менее"))
    }

    @Test("Подсказка к сохранённой отметке объясняет оценку и правило порога")
    func estimatedDepartureHelpExplainsEstimate() {
        let departure = historyDate(2026, 12, 25, 9, 0)
        let help = HistoryText.departureHelp(
            departure,
            calendar: historyCalendar,
            isEstimated: true
        )

        #expect(help.contains("сохранённой отметки"))
        #expect(help.contains("25.12.2026 в 09:00"))
        #expect(help.contains("После перезапуска"))
        #expect(help.contains("оценку"))
        #expect(help.contains("не подтверждённый простой"))
        #expect(help.contains("В порог идёт только подтверждённый простой"))
        #expect(!help.contains("не менее"))
    }
}
