import Foundation

/// Ответ POST api/v1/reviews: нужно только reward_points (обещанные баллы, строкой "50.00"/"0.00").
/// Разбор терпимый: не объект / нет поля / мусор — nil, успех отправки отзыва это не меняет.
struct ReviewRewardResp: Decodable {
    var rewardPoints: Decimal?
    private enum CodingKeys: String, CodingKey { case rewardPoints }
    init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        rewardPoints = ((try? c.decodeIfPresent(LenientDecimal.self, forKey: .rewardPoints)) ?? nil)?.wrappedValue
    }
}

/// «Баллы за отзыв»: тексты подписей (чистые функции, паритет с Android ReviewReward).
enum ReviewRewardText {
    /// Награда включена: баллы строго больше нуля.
    static func isActive(_ points: Decimal?) -> Bool {
        guard let p = points else { return false }
        return p > 0
    }

    /// Баллы без копеек, если целое: 50.00 -> "50", 12.5 -> "12,50".
    static func pointsText(_ points: Decimal) -> String {
        if isWhole(points) {
            return NSDecimalNumber(decimal: points).stringValue
        }
        let f = NumberFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.numberStyle = .decimal
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        return f.string(from: NSDecimalNumber(decimal: points)) ?? "\(points)"
    }

    private static func isWhole(_ p: Decimal) -> Bool {
        var src = p
        var rounded = Decimal()
        NSDecimalRound(&rounded, &src, 0, .down)
        return rounded == p
    }

    /// Склонение «балл / балла / баллов».
    static func pointsWord(_ points: Decimal) -> String {
        if !isWhole(points) { return "балла" }
        let whole = NSDecimalNumber(decimal: points).intValue
        let n = abs(whole) % 100
        let d = n % 10
        if n >= 11 && n <= 14 { return "баллов" }
        if d == 1 { return "балл" }
        if d >= 2 && d <= 4 { return "балла" }
        return "баллов"
    }

    /// «+50 баллов за отзыв от 70 символов»; без порога — «+50 баллов за отзыв». nil — награды нет.
    static func label(points: Decimal?, minLen: Int?) -> String? {
        guard let p = points, isActive(p) else { return nil }
        let base = "+\(pointsText(p)) \(pointsWord(p)) за отзыв"
        let m = minLen ?? 0
        return m > 0 ? "\(base) от \(m) символов" : base
    }

    /// Длина текста без пробелов и переводов строк по краям.
    static func length(_ text: String) -> Int {
        text.trimmingCharacters(in: .whitespacesAndNewlines).count
    }

    /// Подсказка под полем: до порога «N из 70», после — «Баллы будут начислены после публикации». nil — награды нет.
    static func counter(points: Decimal?, minLen: Int?, text: String) -> String? {
        guard isActive(points) else { return nil }
        let m = minLen ?? 0
        let n = length(text)
        if m > 0 && n < m { return "\(n) из \(m)" }
        return "Баллы будут начислены после публикации"
    }

    /// Сообщение после отправки; nil — баллов не обещано.
    static func thanks(points: Decimal?) -> String? {
        guard let p = points, isActive(p) else { return nil }
        return "Спасибо! +\(pointsText(p)) \(pointsWord(p)) придут после проверки отзыва"
    }
}
