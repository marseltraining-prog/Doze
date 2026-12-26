import Foundation

/// Подписи к отметкам и времени простоя в меню.
///
/// Форматирование чистое: момент и календарь передаются явно, поэтому запись
/// зависит только от переданного часового пояса и не читает системные часы.
public enum HistoryText {
    /// Основная подпись времени в строке. Восстановленная после перезапуска
    /// оценка показывается как «≈ 7 ч 15 мин» независимо от подтверждённого
    /// таймера и не наследует форму «не менее». Без оценки вид прежний.
    public static func idleDescription(
        minutes: Int,
        isLowerBound: Bool,
        estimatedMinutes: Int?
    ) -> String {
        if let estimatedMinutes {
            return "≈ \(duration(estimatedMinutes))"
        }
        return idleText(minutes, isLowerBound: isLowerBound)
    }

    /// Короткая подсказка к восстановленной оценке. Не выдаёт её за
    /// подтверждённый простой и поясняет, что порог считается только по нему.
    public static func estimatedIdleHelp() -> String {
        "После перезапуска «≈» — оценка с сохранённой отметки, "
            + "а не подтверждённый простой. "
            + "В порог идёт только подтверждённый простой."
    }

    /// Строка о запуске приложения по данным macOS: «Запущено в 09:00».
    /// Для предыдущих дней добавляется дата, кроме понятного «вчера».
    public static func launch(
        _ launched: Date,
        at now: Date,
        calendar: Calendar = .current
    ) -> String {
        "Запущено \(moment(launched, at: now, calendar: calendar))"
    }

    /// Строка о последней наблюдавшейся отметке: «Уходил в 09:00» для текущих
    /// суток и «Был активен вчера в 09:00» либо «Был активен 24.12 в 09:00»
    /// для предыдущих дней.
    public static func departure(
        _ departure: Date,
        at now: Date,
        calendar: Calendar = .current
    ) -> String {
        let value = moment(departure, at: now, calendar: calendar)
        if calendar.isDate(departure, inSameDayAs: now) {
            return "Уходил \(value)"
        }
        return "Был активен \(value)"
    }

    /// Подсказка к строке о запуске. Объясняет, что это не точный простой:
    /// между запуском и первым наблюдением был пробел, когда приложение могло
    /// быть активно, а история не сохранялась.
    public static func launchHelp(
        _ launched: Date,
        calendar: Calendar = .current
    ) -> String {
        "Последняя доступная отметка — запуск приложения по данным macOS: "
            + "\(fullMoment(launched, calendar: calendar)). "
            + "Возможный пробел — от запуска до первого наблюдения «Простоем»: "
            + "приложение могло быть активно, а точная история неизвестна. "
            + "Поэтому показанное время — не менее, а не точный простой. "
            + "Точный отсчёт начнётся после первого переключения из приложения. "
            + "Время запуска не считается простоем и в порог не входит."
    }

    /// Подсказка к строке о последней наблюдавшейся отметке. Объясняет, что
    /// между отметкой и запуском «Простоя» был возможный пробел, поэтому это
    /// не точный простой и отметка не прибавляется к подтверждённому времени.
    /// Для восстановленной после перезапуска оценки объясняет, что она
    /// приблизительная и в порог идёт только подтверждённый простой.
    public static func departureHelp(
        _ departure: Date,
        calendar: Calendar = .current,
        isEstimated: Bool = false
    ) -> String {
        let mark = fullMoment(departure, calendar: calendar)
        if isEstimated {
            return "Оценка с сохранённой отметки: вы ушли из приложения "
                + "\(mark). После перезапуска «≈» показывает оценку от этой "
                + "отметки: до запуска «Простоя» приложение могло снова стать "
                + "активным. Это не подтверждённый простой. "
                + "В порог идёт только подтверждённый простой."
        }
        return "Последняя наблюдавшаяся отметка — вы ушли из приложения "
            + "\(mark). "
            + "После неё до запуска «Простоя» возможен пробел: приложение могло "
            + "снова стать активным, и этот промежуток не наблюдался. "
            + "Поэтому отметка не доказывает непрерывный простой: показанное "
            + "время — не менее, а не точный простой. Точный отсчёт начнётся "
            + "после следующего переключения из приложения. "
            + "В порог идёт только подтверждённый простой."
    }

    // MARK: - Внутреннее форматирование

    /// «в 09:00», «вчера в 09:00» или «24.12 в 09:00». Дата другого года
    /// записывается с годом: «24.12.2025 в 09:00».
    private static func moment(
        _ date: Date,
        at now: Date,
        calendar: Calendar
    ) -> String {
        let time = clockTime(date, calendar: calendar)
        if calendar.isDate(date, inSameDayAs: now) {
            return "в \(time)"
        }
        if let yesterday = calendar.date(
            byAdding: .day,
            value: -1,
            to: calendar.startOfDay(for: now)
        ), calendar.isDate(date, inSameDayAs: yesterday) {
            return "вчера в \(time)"
        }
        return "\(shortDate(date, year: calendar.component(.year, from: now), calendar: calendar)) в \(time)"
    }

    private static func clockTime(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return "\(twoDigits(parts.hour ?? 0)):\(twoDigits(parts.minute ?? 0))"
    }

    /// Компактная дата: «24.12» в том же году, «24.12.2025» в другом.
    private static func shortDate(
        _ date: Date,
        year currentYear: Int,
        calendar: Calendar
    ) -> String {
        let parts = calendar.dateComponents([.day, .month, .year], from: date)
        let day = twoDigits(parts.day ?? 0)
        let month = twoDigits(parts.month ?? 0)
        let year = parts.year ?? 0
        if year == currentYear {
            return "\(day).\(month)"
        }
        return "\(day).\(month).\(fourDigits(year))"
    }

    /// Полная дата и время для подсказки: «26.12.2026 в 09:00».
    private static func fullMoment(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents(
            [.day, .month, .year, .hour, .minute],
            from: date
        )
        let day = twoDigits(parts.day ?? 0)
        let month = twoDigits(parts.month ?? 0)
        let year = fourDigits(parts.year ?? 0)
        let time = "\(twoDigits(parts.hour ?? 0)):\(twoDigits(parts.minute ?? 0))"
        return "\(day).\(month).\(year) в \(time)"
    }

    private static func twoDigits(_ value: Int) -> String {
        let text = String(value)
        return text.count >= 2 ? text : "0" + text
    }

    private static func fourDigits(_ value: Int) -> String {
        let text = String(value)
        return text.count >= 4 ? text : String(repeating: "0", count: 4 - text.count) + text
    }
}
