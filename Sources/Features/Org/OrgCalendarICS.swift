import SwiftUI
import UIKit

//
//  OrgCalendarICS.swift — «Добавить в календарь» после записи и брони столика.
//  Без доступа к календарю (ключей NSCalendars* в Info нет и новых не добавляем):
//  собираем файл .ics (RFC 5545) и отдаём системному «Поделиться» — оттуда
//  его открывают в «Календаре», сохраняют в «Файлы» или отправляют.
//  Время — в поясе заведения (ShopTime), в файл пишется в UTC («Z»).
//  Круг А (shop), 02.12.2026. Без сервера.
//

enum OrgCalendarICS {
    /// «2026-12-05» + «19:00[:00]» в поясе заведения → момент времени. Мусор — nil.
    static func date(day: String?, time: String?, tz: String?) -> Date? {
        guard let d = day?.trimmingCharacters(in: .whitespaces), d.count >= 10,
              let t = time?.trimmingCharacters(in: .whitespaces), t.count >= 4 else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = ShopTime.zone(tz)
        f.dateFormat = "yyyy-MM-dd HH:mm"
        let hm = t.count >= 5 ? String(t.prefix(5)) : "0" + String(t.prefix(4))
        return f.date(from: String(d.prefix(10)) + " " + hm)
    }

    /// Файл события во временной папке; nil — не удалось записать.
    static func file(title: String, start: Date, end: Date, location: String?, note: String?) -> URL? {
        let utc = DateFormatter()
        utc.locale = Locale(identifier: "en_US_POSIX")
        utc.timeZone = TimeZone(identifier: "UTC")
        utc.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let realEnd = end > start ? end : start.addingTimeInterval(3600)
        var lines: [String] = [
            "BEGIN:VCALENDAR",
            "VERSION:2.0",
            "PRODID:-//Yumurta//RU",
            "CALSCALE:GREGORIAN",
            "METHOD:PUBLISH",
            "BEGIN:VEVENT",
            "UID:\(UUID().uuidString)@yumurta.ru",
            "DTSTAMP:\(utc.string(from: Date()))",
            "DTSTART:\(utc.string(from: start))",
            "DTEND:\(utc.string(from: realEnd))",
            "SUMMARY:\(escape(title))"
        ]
        if let l = location?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty {
            lines.append("LOCATION:\(escape(l))")
        }
        if let n = note?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
            lines.append("DESCRIPTION:\(escape(n))")
        }
        // Напоминание за час.
        lines += ["BEGIN:VALARM", "TRIGGER:-PT1H", "ACTION:DISPLAY", "DESCRIPTION:\(escape(title))", "END:VALARM",
                  "END:VEVENT", "END:VCALENDAR"]
        let text = lines.map(fold).joined(separator: "\r\n") + "\r\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("yumurta-event.ics")
        do {
            try text.data(using: .utf8)?.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Собрать файл и открыть «Поделиться». false — данных не хватило.
    @MainActor @discardableResult
    static func share(title: String, start: Date?, minutes: Int, location: String?, note: String?) -> Bool {
        guard let s = start else { return false }
        let end = s.addingTimeInterval(TimeInterval(max(15, minutes)) * 60)
        guard let url = file(title: title, start: s, end: end, location: location, note: note) else { return false }
        OrgSharePresenter.present([url])
        return true
    }

    /// Экранирование текста RFC 5545: \ ; , и перевод строки.
    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: ";", with: "\\;")
            .replacingOccurrences(of: ",", with: "\\,")
            .replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// Перенос длинных строк (не больше 75 байт; продолжение — с пробела). Символ не режем.
    private static func fold(_ line: String) -> String {
        var out = ""
        var bytes = 0
        for ch in line {
            let n = String(ch).utf8.count
            if bytes + n > 73 {
                out += "\r\n "
                bytes = 1
            }
            out.append(ch)
            bytes += n
        }
        return out
    }
}

/// Системное «Поделиться» поверх самого верхнего экрана (карточка бывает в шторке).
enum OrgSharePresenter {
    @MainActor static func present(_ items: [Any]) {
        let av = UIActivityViewController(activityItems: items, applicationActivities: nil)
        var top = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }?
            .rootViewController
        while let p = top?.presentedViewController { top = p }
        av.popoverPresentationController?.sourceView = top?.view
        top?.present(av, animated: true)
    }
}
