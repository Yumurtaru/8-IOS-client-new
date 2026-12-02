import Foundation

/// Перф №7: набор id избранных заведений в памяти. Чтобы закрасить одно сердечко на
/// заведении, раньше при каждом открытии качался весь `GET api/v1/favorites` (полные
/// объекты магазинов). Теперь набор наполняет любой полный список (Главная, «Избранное»,
/// первое открытие заведения), а тапы по ♥ правят его на месте.
/// Привязан к `Session.accountEpoch`: вход/выход — набор считается не загруженным,
/// сердечки прежнего аккаунта не переживают смену человека.
/// Полностью — с сайта (`is_favorite` в карточке заведения или `favorites/ids`), см. С3.
@MainActor
final class OrgFavIds {
    static let shared = OrgFavIds()
    private init() {}

    /// Избранное могли поменять на сайте или с другого телефона — через 5 минут спросим сервер снова.
    private static let ttl: TimeInterval = 300

    private var ids: Set<Int> = []
    private var epoch: Int = -1
    private var loadedAt: Date?

    /// Свежий набор для текущего аккаунта; nil — не загружен, устарел или сменился вход.
    func fresh() -> Set<Int>? {
        guard epoch == Session.shared.accountEpoch, let at = loadedAt,
              Date().timeIntervalSince(at) < Self.ttl else { return nil }
        return ids
    }

    /// Растёт при каждом тапе по ♥. Вызывающий запоминает его ДО запроса полного списка:
    /// ответ, снятый до нажатия, не должен на 5 минут затереть набор состоянием «до тапа».
    private(set) var version = 0

    /// Полный список с сервера — заменяет набор, если с момента запроса ♥ не нажимали.
    func replace(with list: [Int], ifVersion v: Int) {
        guard v == version else { return }
        ids = Set(list)
        epoch = Session.shared.accountEpoch
        loadedAt = Date()
    }

    /// Успешный тап по ♥. Не загруженный набор не создаём — его заполнит полный список.
    func mark(_ id: Int, on: Bool) {
        version += 1
        guard epoch == Session.shared.accountEpoch, loadedAt != nil else { return }
        if on { ids.insert(id) } else { ids.remove(id) }
    }
}
