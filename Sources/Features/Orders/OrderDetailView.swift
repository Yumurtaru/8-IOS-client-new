import SwiftUI
import MapKit
import SafariServices

//  OrderDetailView.swift
//  Yumurta — premium iOS-клиент. Экран 6 (detail) «Заказ №…».
//
//  Init-сигнатура: OrderDetailView(id: Int, onChat: @escaping (Int) -> Void)
//    id     — orderId.
//    onChat — открыть чат с заведением по этому заказу (навигацию решает вызывающая сторона).
//
//  Данные 1:1 со старым клиентом:
//    GET  api/v1/orders/{id}          → OrderDetail  (status, items, суммы Double?…)
//    GET  api/v1/orders/{id}/track    → TrackData    (courierLat/Lng, courierName/Phone, etaMinutes, status)
//    GET  api/v1/orders/{id}/reorder  → ReorderData  (повтор заказа: shopId/Name/Slug + items)
//  Деньги — Double? → Money.format(Money.parse(x)) (Decimal).
//
//  Таймлайн статусов строится машиной OrderFlow (new→accepted→preparing→ready→in_delivery→done; cancelled).
//  Пин курьера и таймлайн говорят на том же «золотом» визуальном языке, что лента в списке.

extension Notification.Name {
    /// Пришёл/нажат push о заказе (object — id заказа, Int). Открытые деталь
    /// заказа и чат по нему перечитываются сразу, а не ждут опроса (до 24 с).
    static let ymOrderPushed = Notification.Name("ym.orderPushed")
    /// «Повторить» для заказа, чья деталь уже открыта сверху (object — id, Int): экран
    /// сам забирает просьбу, иначе она терялась (take(_:) звали только после загрузки).
    static let ymOrderRepeatAsked = Notification.Name("ym.orderRepeatAsked")
}

// MARK: - CourierPoint (аннотация карты)

private struct CourierPoint: Identifiable {
    let id = UUID()
    let coordinate: CLLocationCoordinate2D
}

// MARK: - Локальные типы действий (Models.swift не трогаем — контракт аддитивный)

/// Обёртка ссылки оплаты для .sheet(item:) (openURL/SafariView).
struct PayLink: Identifiable {
    let id = UUID()
    let url: URL
}

/// Тело отзыва: POST api/v1/reviews {order_id, rating, rating_food?, rating_delivery?, rating_service?, text?, photos?}.
/// camelCase → snake_case через API.encoder (.convertToSnakeCase) — 1:1 с Android createReview.
/// nil-поля не кодируются (synthesized encodeIfPresent): «не оценивал» = поля нет.
private struct OrderReviewBody: Encodable {
    let orderId: Int
    let rating: Int
    let ratingFood: Int?
    let ratingDelivery: Int?
    let ratingService: Int?
    let text: String?
    let photos: [String]?
    // П-72 п.5 (необязательные): видео и «понравилось» по блюдам
    var mediaIds: [Int]? = nil
    var items: [ReviewLikeItem]? = nil
}

// MARK: - OrderDetailViewModel

@MainActor
final class OrderDetailViewModel: ObservableObject {
    let id: Int
    @Published var order: OrderDetail?
    @Published var track: TrackData?
    @Published var loading = true
    @Published var reorderInFlight = false
    @Published var reorderDone = false     // сервер повторил заказ → корзина обновлена

    // Действия по заказу (паритет с Android): отмена / онлайн-оплата / отзыв / NPS.
    @Published var actionBusy = false      // общий busy для одиночных действий (cancel/pay/review/nps)
    @Published var toast: String?          // единый тост-результат действия
    @Published var reviewSent = false      // локальный флаг «отзыв отправлен» (сервер флага не отдаёт)
    @Published var reviewAlready = false   // П-23.1: 409 при отправке — отзыв уже оставлен
    @Published var npsSent = false         // локальный флаг «NPS отправлен»
    @Published var payLink: PayLink?       // ссылка YooKassa → открыть во внешнем браузере

    private var pollTimer: Timer?
    private var pollTick: Int = 0
    /// Тик опроса ещё идёт (медленная сеть, повторы до ~60 с) — следующий
    /// не ставим поверх: раньше запросы копились каждые 8 с.
    private var pollBusy = false

    init(id: Int) { self.id = id }

    /// Заказ не загрузился (сеть, 5xx). Раньше это показывалось как «Заказ не
    /// найден» без кнопки повтора, а повторная загрузка с ошибкой стирала уже
    /// открытый заказ.
    @Published var loadError: String?

    func load() async {
        loading = true
        async let t: TrackData?   = try? await API.shared.get("api/v1/orders/\(id)/track")
        do {
            let g = orderGen
            let o: OrderDetail = try await API.shared.get("api/v1/orders/\(id)")
            // Ответ, начатый до действия (reload после отмены), свежий заказ не затирает.
            if g == orderGen { order = o; orderGen &+= 1 }
            loadError = nil
        } catch is CancellationError {
        } catch {
            if order == nil {
                loadError = (error as? LocalizedError)?.errorDescription ?? "Не удалось загрузить заказ"
            }
        }
        track = await t
        if track != nil { trackOkAt = Date(); updateTrackStale() }
        loading = false
    }

    /// Последний успешный ответ трека; дольше 45 с без него (опрос раз в 8 с) — позиция
    /// курьера «давно не обновлялась» (как Android CourierTrackLogic.isStale).
    private var trackOkAt: Date?
    @Published private(set) var trackStale = false
    func updateTrackStale() {
        let enRoute = OrderFlow.isEnRoute(order?.status ?? track?.status)
        // Не «в пути» — трек не опрашиваем, отсчёт не ведём; стал «в пути» — отсчёт с этого
        // момента (иначе старая метка с «Готовится» сразу давала «обновлялась давно»).
        if !enRoute { trackOkAt = nil } else if trackOkAt == nil { trackOkAt = Date() }
        let s = enRoute && (trackOkAt.map { Date().timeIntervalSince($0) > 45 } ?? false)
        if s != trackStale { trackStale = s }
    }

    /// Перезагрузка после действия (отмена меняет статус → перерисовать таймлайн/кнопки).
    /// coalesce: true (push, WebSocket, возврат в приложение) — Круг Ц: идущий или свежий (< 2 с) запрос этого
    /// заказа общего слоя OrderFetchHub переиспользуется; по умолчанию (после действий) — всегда свежий GET.
    func reload(coalesce: Bool = false) async {
        // Поколение: поздний ответ опроса, начатого ДО действия (отмена и т. п.),
        // не должен затирать свежий заказ старым статусом.
        orderGen &+= 1
        if let o: OrderDetail = await OrderFetchHub.order(id, fresh: !coalesce) { order = o; orderGen &+= 1 }
        if let t: TrackData   = await OrderFetchHub.track(id, fresh: !coalesce) {
            track = t; trackOkAt = Date(); updateTrackStale()
        }
    }
    /// Круг Ц: шторка чата этого заказа открыта поверх карточки — опрос и сокет не запускаем.
    var trackingSuspended = false
    private var orderGen = 0

    // MARK: Действия

    /// Отмена заказа: POST api/v1/orders/{id}/cancel (без тела). По успеху — перезагрузка.
    func cancel() async {
        guard !actionBusy else { return }
        actionBusy = true; defer { actionBusy = false }
        do {
            try await API.shared.postVoid("api/v1/orders/\(id)/cancel")
            Haptics.success(); toast = "Заказ отменён"
            await reload()
        } catch {
            Haptics.error(); toast = (error as? LocalizedError)?.errorDescription ?? "Не удалось отменить заказ"
            // Ответ не дошёл (обрыв связи, таймаут, 5xx): отмена могла пройти. «Не удалось»
            // как окончательное вводило в заблуждение — перечитываем заказ и просим сверить статус.
            var reloaded = false
            if let a = error as? APIError, a.isUnknownOutcome, a.rejectStatus == nil {
                var maybeDone = false
                switch a {
                case .timeout, .network: maybeDone = true
                // .server — это и 5xx, и 200 с success:false (окончательный отказ): «могла пройти» только у общего текста 5xx.
                case .server(let m): maybeDone = m == APIError.serverText("Ошибка сервера", status: 500)
                case .http(let code): maybeDone = code >= 500
                default: break
                }
                if maybeDone {
                    toast = "Нет ответа от сервера — отмена могла пройти. Проверьте статус заказа"
                    await reload()
                    reloaded = true
                }
            }
            // П-20.3: 422 «Заказ уже отменён» / «уже готовится» — статус на экране
            // устарел: перечитываем заказ, чтобы кнопка «Отменить» ушла.
            if !reloaded, let s = (error as? APIError)?.rejectStatus, s == 409 || s == 422 { await reload(); reloaded = true }
            // Любая другая ошибка, кроме входа: статус на экране мог устареть — перечитываем (как Android).
            if !reloaded {
                var needLogin = false
                if let a = error as? APIError {
                    switch a {
                    case .unauthorized, .guestNeedsLogin, .notConnected: needLogin = true
                    default: break
                    }
                }
                if !needLogin { await reload() }
            }
        }
    }

    /// Онлайн-оплата: POST api/v1/orders/{id}/pay-online → PayOnlineResp(confirmation_url).
    /// По успеху — открываем confirmation_url (система/SafariView через openURL).
    func payOnline() async {
        guard !actionBusy else { return }
        actionBusy = true; defer { actionBusy = false }
        do {
            let resp: PayOnlineResp = try await API.shared.post("api/v1/orders/\(id)/pay-online")
            if let link = resp.confirmationUrl, let url = URL(string: link), (url.scheme ?? "").lowercased() == "https" {
                Haptics.light(); payLink = PayLink(url: url)
            } else if let link = resp.confirmationUrl, let url = URL(string: link), (url.scheme ?? "").lowercased() == "http" {
                // http — не встроенно: открываем в системном Safari.
                Haptics.light(); UIApplication.shared.open(url, options: [:], completionHandler: nil)
            } else {
                Haptics.warning(); toast = "Не удалось открыть оплату"
            }
        } catch {
            Haptics.error(); toast = (error as? LocalizedError)?.errorDescription ?? "Ошибка оплаты"
            // 409/422 («уже оплачен», «заказ отменён») — карточка устарела:
            // перечитываем, иначе «Оплатить» оставалась и отвечала тем же отказом.
            if let s = (error as? APIError)?.rejectStatus, s == 409 || s == 422 { await reload() }
        }
    }

    /// Круг Т: была попытка отзыва без внятного ответа сервера (обрыв/таймаут) — последующий 409 = наш же отзыв.
    private var reviewAttemptUnknown = false
    /// Круг Т: обрыв связи или таймаут — исход запроса неизвестен (401/5xx/разбор — известен: не принято).
    private static func isNetworkDrop(_ e: Error) -> Bool {
        if let a = e as? APIError {
            switch a {
            case .network, .timeout: return true
            default: return false
            }
        }
        return (e as? URLError)?.code == .timedOut
    }

    /// Отзыв: POST api/v1/reviews {order_id, rating, text}. Контракт 1:1 с Android createReview.
    func sendReview(rating: Int, food: Int, delivery: Int, service: Int, text: String, photos: [ReviewPhoto], extras: ReviewExtras? = nil) async {
        guard !actionBusy else { return }
        // Сервер (А719) отклоняет отзыв без оценки или с оценкой < 1 (422 «Поставьте оценку от 1 до 5»):
        // 0 и «без оценки» в запрос не отправляем.
        guard (1...5).contains(rating) else { Haptics.warning(); toast = "Поставьте оценку от 1 до 5"; return }
        if extras?.uploading == true { Haptics.warning(); toast = "Дождитесь загрузки видео"; return }
        actionBusy = true; defer { actionBusy = false }
        // Пробелы и пустые строки по краям не отправляем: «   » уходило отзывом-пустышкой.
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // base64 без переносов строк — вне главного потока (до 5 фото ≈ несколько МБ).
        let jpegs = photos.map { $0.jpeg }
        let b64: [String] = await Task.detached(priority: .userInitiated) {
            jpegs.map { $0.base64EncodedString() }
        }.value
        func part(_ v: Int) -> Int? { (1...5).contains(v) ? v : nil }
        do {
            // retryKey: повтор после обрыва уходит с тем же Idempotency-Key и теми же байтами тела.
            let sent: ReviewRewardResp = try await API.shared.post("api/v1/reviews",
                body: OrderReviewBody(orderId: id, rating: rating,
                                      ratingFood: part(food), ratingDelivery: part(delivery), ratingService: part(service),
                                      text: t.isEmpty ? nil : t, photos: b64.isEmpty ? nil : b64,
                                      mediaIds: (extras?.mediaIds).flatMap { $0.isEmpty ? nil : $0 },
                                      items: (extras?.likeItems).flatMap { $0.isEmpty ? nil : $0 }),
                retryKey: true)
            Haptics.success(); reviewSent = true
            toast = ReviewRewardText.thanks(points: sent.rewardPoints) ?? "Спасибо за отзыв!"
        } catch APIError.decoding {
            // Отзыв принят (2xx), но тело ответа не разобралось — это успех, просто без суммы баллов.
            Haptics.success(); reviewSent = true; toast = "Спасибо за отзыв!"
        } catch let e as APIError where e.rejectStatus == 409 {
            if reviewAttemptUnknown {
                // Круг Т: прошлая попытка оборвалась с неизвестным исходом и сервер дедупликации не знает —
                // 409 значит, что отзыв сохранён именно ею: это успех.
                Haptics.success(); reviewSent = true; toast = "Спасибо за отзыв!"
                return
            }
            // П-23.1: 409 — отзыв по заказу уже есть: форму прячем, не «ошибка».
            Haptics.warning(); reviewAlready = true
            toast = e.errorDescription ?? "Отзыв уже оставлен"
        } catch {
            // Круг Т: не отказ сервера (обрыв, таймаут) — исход неизвестен.
            if Self.isNetworkDrop(error) { reviewAttemptUnknown = true }
            Haptics.error(); toast = (error as? LocalizedError)?.errorDescription ?? "Не удалось отправить отзыв"
        }
    }

    /// NPS (опционально): POST api/v1/orders/{id}/nps {score, comment}. Тело — общий NpsBody.
    func sendNps(score: Int, comment: String) async {
        guard !actionBusy else { return }
        actionBusy = true; defer { actionBusy = false }
        do {
            try await API.shared.postVoid("api/v1/orders/\(id)/nps",
                body: NpsBody(score: score, comment: comment.isEmpty ? nil : comment))
            Haptics.success(); npsSent = true; toast = "Спасибо за оценку!"
        } catch {
            Haptics.error(); toast = (error as? LocalizedError)?.errorDescription ?? "Не удалось отправить оценку"
        }
    }

    /// Живой опрос трекинга (8с) — только пока заказ активен (в пути / готовится).
    func startTrackingIfActive() {
        guard OrderFlow.isActive(order?.status ?? track?.status), !trackingSuspended else { return }
        startRealtime()
        pollTimer?.invalidate()
        pollTick = 0
        pollTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                // До проверки «тик ещё идёт»: зависший запрос тоже делает позицию устаревшей.
                self.updateTrackStale()
                guard !self.pollBusy else { return }
                // Опрос — как до живых обновлений (каждые 8 с): положение курьера по WebSocket
                // не приходит, точка и время прибытия двигаются только опросом. Живые события —
                // надстройка сверху (мгновенно), опрос они не прореживают.
                self.pollBusy = true
                defer { self.pollBusy = false }
                // Курьера и время прибытия сервер отдаёт только «в пути» (v1 /track при in_delivery):
                // на «Готовится» трек каждые 8 с — сотни пустых запросов за ожидание.
                let enRoute = OrderFlow.isEnRoute(self.order?.status ?? self.track?.status)
                if enRoute, let t: TrackData = try? await API.shared.get("api/v1/orders/\(self.id)/track") {
                    self.track = t
                    self.trackOkAt = Date()
                    self.updateTrackStale()
                }
                // Заказ перечитываем: в пути — каждый третий тик (24 с); иначе — раз в ~30 с,
                // при живом WebSocket — раз в ~60 с (события WS перечитывают сразу). Продавец
                // мог изменить состав — на открытом экране это появится само.
                self.pollTick &+= 1
                let every = enRoute ? 3 : (self.rtLive ? 8 : 4)
                if self.pollTick % every == 0 {
                    let gen = self.orderGen
                    if let o: OrderDetail = try? await API.shared.get("api/v1/orders/\(self.id)"),
                       gen == self.orderGen {
                        self.order = o
                    }
                }
                // Заказ завершён или отменён — опрос больше не нужен (раньше шёл,
                // пока открыт экран). Проверку оплаты это не трогает.
                if let st = self.order?.status ?? self.track?.status, !OrderFlow.isActive(st) {
                    self.pollTimer?.invalidate(); self.pollTimer = nil
                    self.stopRealtime()
                }
            }
        }
    }

    // MARK: Мгновенные обновления (Net/OrderRealtime.swift)
    private var rtTask: Task<Void, Never>?
    private var rtLive = false
    private var rtEventTask: Task<Void, Never>?

    /// Подключение к живым обновлениям заказа; повторный вызов при живой задаче ничего не делает.
    private func startRealtime() {
        guard rtTask == nil else { return }
        let oid = id
        rtTask = Task { [weak self] in
            await OrderRealtime.watch(orderId: oid, onLive: { live in
                self?.rtLive = live
            }, onEvent: {
                guard let self else { return }
                // Несколько событий подряд — одно перечитывание.
                OrderFetchInvalidation.invalidate(self.id)   // Круг Ц: событие WebSocket — кэш до него устарел
                self.rtEventTask?.cancel()
                self.rtEventTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    if Task.isCancelled { return }
                    await self?.reload(coalesce: true)   // Круг Ц: событие + push одного изменения — один GET
                }
            })
            // watch закончился сам (выход из аккаунта и т.п.): освобождаем место — следующий
            // startRealtime снова подключится (иначе guard rtTask == nil держал бы его выключенным).
            if !Task.isCancelled { self?.rtTask = nil; self?.rtLive = false }
        }
    }

    private func stopRealtime() {
        rtTask?.cancel(); rtTask = nil
        rtEventTask?.cancel(); rtEventTask = nil
        rtLive = false
    }

    /// Пауза опроса в фоне: только таймер, проверка оплаты идёт дальше.
    /// Возобновляет startTrackingIfActive при возврате в приложение.
    func pauseTracking() { pollTimer?.invalidate(); pollTimer = nil; stopRealtime() }

    func stopTracking() {
        pollTimer?.invalidate(); pollTimer = nil
        stopRealtime()
        // Проверка оплаты после ухода с экрана не нужна: раньше она ещё до 30 с
        // дёргала сервер, а два наложившихся цикла снимали блокировку «Оплатить»
        // раньше времени.
        paymentRefreshTask?.cancel(); paymentRefreshTask = nil
        checkingPayment = false
    }
    private var paymentRefreshTask: Task<Void, Never>?
    /// До какого момента ждём подтверждения оплаты: ушли на чат и вернулись
    /// в эти ~30 с — проверку продолжаем, иначе «Оплатить» снова было активно.
    private var paymentCheckUntil: Date?
    func resumePaymentCheckIfNeeded() {
        guard let until = paymentCheckUntil, until > Date(),
              (order?.paymentStatus ?? "").lowercased() != "paid" else { paymentCheckUntil = nil; return }
        startPaymentRefresh(resume: true)
    }
    func startPaymentRefresh(resume: Bool = false) {
        if !resume { paymentCheckUntil = Date().addingTimeInterval(30) }
        paymentRefreshTask?.cancel()
        paymentRefreshTask = Task { [weak self] in await self?.refreshAfterPayment() }
    }

    /// Закрыли страницу оплаты — перечитываем заказ. Раньше экран продолжал
    /// показывать «Оплатить», и человек мог заплатить второй раз. Уведомление
    /// ЮKassa доходит до сервера с задержкой, поэтому смотрим ещё раз через 3 с.
    /// Уведомление ЮKassa бывает и через 10–20 с: проверяем до ~30 с, а кнопка
    /// «Оплатить» всё это время заблокирована. Раньше после двух проверок она
    /// снова становилась активной, и можно было создать второй платёж.
    @Published var checkingPayment = false
    func refreshAfterPayment() async {
        checkingPayment = true
        defer { if !Task.isCancelled { checkingPayment = false } }
        for attempt in 0..<10 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 3_000_000_000) }
            if Task.isCancelled { return }
            // Лёгкая ручка payment-status: сервер сам перепроверяет оплату у ЮKassa.
            // Заказ целиком перечитываем на первом проходе, при смене статуса оплаты
            // и если ручка не ответила (старый сервер, сеть).
            let live: PaymentStatusData? = try? await API.shared.get("api/v1/orders/\(id)/payment-status", fresh: true)
            let liveStatus = live?.paymentStatus?.lowercased()
            if attempt == 0 || liveStatus == nil || liveStatus != (order?.paymentStatus ?? "").lowercased() {
                if let o: OrderDetail = try? await API.shared.get("api/v1/orders/\(id)") {
                    order = o
                    if (o.paymentStatus ?? "").lowercased() == "paid" { return }
                }
            }
        }
    }

    /// Текст ошибки повтора заказа (раньше была только вибрация: кнопка молча
    /// «не срабатывала», и человек не понимал почему).
    @Published var reorderError: String?

    /// Повторить заказ: сервер возвращает состав → кладём в корзину (single-store cart).
    ///
    /// Если корзина занята ДРУГИМ заведением, состав не подменяем молча, а
    /// отдаём его наружу через `pendingReorder` — экран спросит подтверждение
    /// тем же диалогом, что и карточка товара. Раньше набранная корзина другого
    /// заведения исчезала без предупреждения.
    func repeatOrder(cart: Cart) async {
        guard !reorderInFlight else { return }
        // reorderDone сбрасываем: после первого удачного повтора неудачный второй
        // уводил в корзину, а ошибка оставалась на скрытом табе.
        reorderInFlight = true; reorderError = nil; reorderDone = false
        defer { reorderInFlight = false }
        // GET api/v1/orders/{id}/reorder → ReorderData (как в старом клиенте: Reorder.perform).
        // Сбой и «нечего повторять» различаем: раньше на всё — «Проверьте
        // соединение», даже когда сервер ответил текстом или все позиции сняты.
        let data: ReorderData
        do {
            data = try await API.shared.get("api/v1/orders/\(id)/reorder")
        } catch is CancellationError {
            return
        } catch {
            Haptics.warning()
            reorderError = (error as? LocalizedError)?.errorDescription
                ?? "Не удалось повторить заказ. Проверьте соединение и попробуйте ещё раз."
            return
        }
        guard let shopId = data.shopId, let items = data.items, !items.isEmpty else {
            Haptics.warning()
            reorderError = "Позиции этого заказа больше не продаются."
            return
        }
        // Конвертация ReorderItem → CartLine (single-store: одна корзина = один магазин).
        // Ключ строки — как у обычного добавления (Cart.add): «<товар>-<добавки по
        // возрастанию через запятую>». Раньше был свой «reorder-…-<индекс>», и тот же
        // товар из карточки ложился второй строкой. Две строки одного товара с разными
        // добавками ключи по-прежнему различают; одинаковые ключи сливаем суммой количества.
        // П-81 №3: qty_step сервер отдаёт в позициях заказа (orders/{id}), а /reorder его может не прислать —
        // берём шаг из уже загруженного заказа по товару (как Android).
        var stepByProduct: [Int: Double] = [:]
        for oi in order?.items ?? [] {
            if let p = oi.productId, let st = oi.qtyStep, st > 0 { stepByProduct[p] = st }
        }
        var lines: [CartLine] = []
        for it in items {
            // Позиция без товара или с нулевым/отрицательным количеством — невалидна, в корзину не кладём.
            guard let pid = it.productId, (it.qty ?? 1) > 0 else { continue }
            let mods = it.modifierIds ?? []
            let key = OrderDetailViewModel.cartKey(pid, mods)
            if let i = lines.firstIndex(where: { $0.key == key }) {
                lines[i].qty = OrderDetailViewModel.addQty(lines[i].qty, it.qty ?? 1)
                continue
            }
            var line = CartLine(key: key,
                                productId: pid,
                                name: it.name ?? "Товар",
                                unitPrice: it.unitPrice ?? it.price ?? 0,
                                qty: it.qty ?? 1,
                                modifierIds: mods,
                                modsLabel: it.modifiersLabel ?? "",
                                photo: it.photo)
            line.photoThumb = it.imageThumb
            line.unit = it.unit
            line.qtyFractional = it.qtyFractional
            line.qtyPresets = it.qtyPresets
            if let st = it.qtyStep, st > 0 { line.qtyStep = st } else if let st = stepByProduct[pid] { line.qtyStep = st }
            lines.append(line)
        }
        guard !lines.isEmpty else {
            Haptics.warning()
            reorderError = "Позиции этого заказа больше не продаются."
            return
        }
        // Часть состава сервер отфильтровал (товар снят с продажи) — скажем об
        // этом, но ПОСЛЕ применения: иначе текст «добавили остальные» висел бы
        // под диалогом подтверждения, когда ещё ничего не добавлено.
        let partialText = reorderPartialText(lines: lines, served: items.count)
        // AT-3: неотвеченное оформление — сначала его исход (текст — на этом экране).
        if cart.checkLocked() {
            Haptics.warning()
            reorderError = OrderDetailViewModel.lockedText
            return
        }
        // Корзина не пуста — спрашиваем: другое заведение — заменить; то же —
        // «Добавить к корзине» или «Заменить корзину». Раньше набранные товары того же
        // заведения молча заменялись составом старого заказа.
        if !cart.isEmpty {
            pendingReorder = (lines, shopId, data.shopName, data.shopSlug, partialText)
            conflictShopName = data.shopName
            reorderAskSameShop = cart.shopId == shopId
            reorderAskShown = true
            return
        }
        applyReorder(lines, shopId: shopId, shopName: data.shopName, shopSlug: data.shopSlug, partialText: partialText, cart: cart)
    }

    /// «Добавлено N из M» — сравниваем с СОСТАВОМ ЗАКАЗА, как Android: /reorder сам
    /// выкидывает снятые и закончившиеся товары, и сравнение с его ответом почти
    /// никогда не замечало пропажу. Подарки (цена 0) и убранные позиции не считаем.
    /// Состава заказа нет — по-старому: строк меньше, чем прислал сервер.
    private func reorderPartialText(lines: [CartLine], served: Int) -> String? {
        let wantedIds: [Int] = (order?.items ?? []).compactMap { oi -> Int? in
            guard let pid = oi.productId, pid > 0 else { return nil }
            let price: Decimal = oi.price ?? 0
            let qty: Double = oi.qty ?? 1
            return (price > 0 && qty > 0) ? pid : nil
        }
        let wanted = Set(wantedIds).count
        let got = Set(lines.map { $0.productId }).count
        if wanted > 0 {
            return wanted > got ? "Добавлено \(got) из \(wanted) — остальных товаров сейчас нет в продаже." : nil
        }
        return lines.count < served ? "Часть позиций больше не продаётся — добавили остальные." : nil
    }

    /// Ключ строки корзины — тот же, что строит Cart.add: товар + добавки по возрастанию через запятую.
    static func cartKey(_ productId: Int, _ modifierIds: [Int]) -> String {
        "\(productId)-\(modifierIds.sorted().map(String.init).joined(separator: ","))"
    }

    /// Сумма количеств с округлением до тысячных (как Cart.add: без хвостов Double).
    static func addQty(_ a: Double, _ b: Double) -> Double {
        ((a + b) * 1000).rounded() / 1000
    }

    /// «Добавить к корзине»: строки с тем же ключом складываются (как повторное
    /// добавление из карточки), новые встают в конец. Цену пересчитает оформление.
    static func mergeLines(_ current: [CartLine], with added: [CartLine]) -> [CartLine] {
        var out = current
        for l in added {
            if let i = out.firstIndex(where: { $0.key == l.key }) {
                out[i].qty = addQty(out[i].qty, l.qty)
                out[i].serverWholesale = nil
            } else {
                out.append(l)
            }
        }
        return out
    }

    /// Состав, ожидающий ответа «заменить / добавить» (корзина не пуста).
    @Published var conflictShopName: String?
    /// Показан вопрос о корзине. В set алерта гасим только этот флаг — состав живёт до кнопки.
    @Published var reorderAskShown = false
    /// true — в корзине то же заведение: «Добавить к корзине» / «Заменить корзину».
    @Published var reorderAskSameShop = false
    var pendingReorder: (lines: [CartLine], shopId: Int, shopName: String?, shopSlug: String?, partialText: String?)?

    func applyReorder(_ lines: [CartLine], shopId: Int, shopName: String?, shopSlug: String?, partialText: String?, cart: Cart) {
        // AT-3: исход прошлого оформления неизвестен — корзину не заменяем.
        guard cart.setLines(lines, shopId: shopId, shopName: shopName, shopSlug: shopSlug) else {
            Haptics.warning()
            reorderError = OrderDetailViewModel.lockedText
            return
        }
        reorderError = partialText
        Haptics.success()
        // Добавилось не всё — остаёмся на заказе, чтобы человек увидел «Добавлено N из M»
        // (как Android); переход в корзину прятал этот текст.
        reorderDone = partialText == nil
    }

    /// AT-3: корзину нельзя менять, пока исход прошлого оформления неизвестен.
    static let lockedText = "Прошлое оформление не завершилось — заказ мог создаться. Откройте корзину → «Оформить» и узнайте исход, потом повторяйте заказ."

    /// add — «Добавить к корзине» (только то же заведение), иначе корзина заменяется.
    func confirmPendingReorder(cart: Cart, add: Bool = false) {
        guard let p = pendingReorder else { return }
        pendingReorder = nil; conflictShopName = nil; reorderAskShown = false
        let lines = (add && cart.shopId == p.shopId) ? OrderDetailViewModel.mergeLines(cart.lines, with: p.lines) : p.lines
        applyReorder(lines, shopId: p.shopId, shopName: p.shopName, shopSlug: p.shopSlug, partialText: p.partialText, cart: cart)
    }

    func cancelPendingReorder() { pendingReorder = nil; conflictShopName = nil; reorderAskShown = false }
}

// MARK: - OrderDetailView (screen: detail)

struct OrderDetailView: View {
    let id: Int
    /// Открыть чат с заведением по этому заказу.
    var onChat: (Int) -> Void

    @EnvironmentObject private var cart: Cart
    @EnvironmentObject private var router: DeepLinkRouter
    @StateObject private var vm: OrderDetailViewModel

    @State private var region = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 55.751, longitude: 37.618),
        span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02))

    init(id: Int, onChat: @escaping (Int) -> Void) {
        self.id = id
        self.onChat = onChat
        _vm = StateObject(wrappedValue: OrderDetailViewModel(id: id))
    }

    private var courierCoord: CLLocationCoordinate2D? {
        guard let lat = vm.track?.courierLat, let lng = vm.track?.courierLng else { return nil }
        // 0,0 — «точки ещё нет» (курьер назначен, геопозиция не пришла): раньше
        // карта показывала пин в океане у Африки.
        guard lat != 0 || lng != 0 else { return nil }
        let c = CLLocationCoordinate2D(latitude: lat, longitude: lng)
        // NaN / за пределами ±90, ±180 — как «нет координат» (иначе карта падает).
        guard CLLocationCoordinate2DIsValid(c) else { return nil }
        return c
    }

    /// Круг Х: ключ смены статуса для VoiceOver — отдельным свойством, чтобы не утяжелять проверку типов body.
    private var statusKey: String { vm.order?.statusTitle ?? vm.order?.status ?? "" }

    var body: some View { AnyView(rootScreenBody) }

    // Стирание типа корня (как в ProfileView, 4847301): глубокий тип View переполнял стек.
    @ViewBuilder private var rootScreenBody: some View {
        ScrollView {
            if vm.loading && vm.order == nil {
                VStack(spacing: YMSpace.md) {
                    SkeletonBox().frame(height: 200)
                    SkeletonBox().frame(height: 240)
                }
                .padding(YMSpace.xl)
            } else if let o = vm.order {
                VStack(spacing: YMSpace.lg) {
                    // Паритет с Android: заведение и время заказа под заголовком.
                    if let head = headerLine(o) {
                        Text(head)
                            .font(YMFont.caption).foregroundStyle(YMColor.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if OrderFlow.isActive(o.status), courierCoord != nil {
                        mapCard
                    }
                    // Паритет с Android: курьер назначен, а точки ещё нет (нет
                    // геопозиции, первая минута смены) — плашку с именем и
                    // звонком всё равно показываем; раньше она пряталась вместе с картой.
                    if OrderFlow.isActive(o.status), courierCoord != nil || courierKnown {
                        courierPlate
                    }
                    timelineCard(o)
                    // А63: комментарий клиента к записи на услугу.
                    if let note = clientNote(o) { clientNoteCard(note) }
                    // П-83 пп. 7, 9: «Оставить у двери», получатель, фото доставки.
                    OrderDoorInfoCard(order: o)
                    if canPay(o) { payCard(o) }          // онлайн-оплата (неоплаченный online-заказ)
                    // П-72 п.4: «Нет в наличии… Замена…» — принять / отказаться.
                    OrderSubstitutionsSection(order: o, orderId: id, onChanged: { await vm.reload() })
                    if let ch = o.changes, !ch.isEmpty { changesCard(ch) }
                    itemsCard(o)
                    // П-23.1: форма отзыва — по can_review сервера; NPS — как раньше.
                    if showReviewCard(o) { reviewCard(o) }
                    if showNpsCard(o) { npsCard(o) }      // NPS (для доставленных)
                    actionButtons(o)
                }
                .padding(.horizontal, YMSpace.xl)
                .padding(.vertical, YMSpace.lg)
            } else if let e = vm.loadError {
                // Ошибка загрузки — с повтором, а не «Заказ не найден».
                ErrorRetryView(message: e) {
                    Task { await vm.load(); if visible { vm.startTrackingIfActive() } }   // Круг У: ушли с экрана во время загрузки — слежение не запускаем
                }
                .padding(.top, 60)
            } else {
                emptyBox
            }
        }
        // Комментарий к отзыву многострочный: «Ввод» — новая строка, клавиатуру
        // было не убрать, и она закрывала «Отправить отзыв» и оценку. Теперь жестом.
        .scrollDismissesKeyboard(.interactively)
        .background(YMUi.screenBg.ignoresSafeArea())
        .navigationTitle(navTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await vm.load()
            if !Task.isCancelled { vm.startTrackingIfActive(); vm.resumePaymentCheckIfNeeded() }   // экран успели закрыть — опрос не запускаем
            // Кнопка «Повторить» из push или виджета (yumurta://order/<id>?repeat=1).
            if !Task.isCancelled, vm.order != nil, OrderRepeatIntent.take(id) { await vm.repeatOrder(cart: cart) }
        }
        .onDisappear { visible = false; vm.stopTracking() }
        .onAppear { visible = true }
        // Круг Х: смена статуса на открытом экране объявляется VoiceOver.
        .onChange(of: statusKey) { new in
            guard !new.isEmpty else { return }
            if let prev = announcedStatus, prev != new, visible { A11yAnnounce.post("Статус заказа: \(new)") }
            announcedStatus = new
        }
        // Просьба оценить приложение: заказ получен и отзыв 4–5 или возврат к доставленному заказу.
        .reviewPrompt(orderId: id, isDone: OrderFlow.isDone(vm.order?.status),
                      goodReview: vm.reviewSent && reviewRating >= 4)
        // Вернулись в приложение — статус и курьер могли смениться, пока оно
        // было свёрнуто: перечитываем сразу и снова включаем опрос (он
        // останавливается сам, когда заказ завершён).
        .onChange(of: scenePhase) { phase in
            // Ушли в фон — таймер опроса снимаем: иначе при возврате просроченный
            // тик срабатывал сразу вместе с перечитыванием ниже (двойной запрос трека).
            // Проверку оплаты не трогаем — человек может вернуться из приложения банка.
            if phase == .background, vm.order != nil { vm.pauseTracking(); return }
            guard phase == .active, visible, vm.order != nil else { return }
            // Пока шёл reload, экран могли закрыть — без проверки опрос
            // перезапускался после onDisappear и тикал вхолостую.
            Task { await vm.reload(coalesce: true); if visible { vm.startTrackingIfActive() } }
        }
        // Повторный push об ЭТОМ заказе, пока экран открыт: раньше новый статус
        // или состав появлялись только с опросом (заказ — раз в 24 с).
        .onReceive(NotificationCenter.default.publisher(for: .ymOrderPushed)) { n in
            guard (n.object as? Int) == id, visible, vm.order != nil else { return }
            Task { await vm.reload(coalesce: true); if visible { vm.startTrackingIfActive() } }   // Круг Ц: общий слой — один GET на push, WebSocket и Live Activity
        }
        // Круг Ц: шторка чата ЭТОГО заказа поверх карточки (RootTabView, coord.chatOrderId) — onDisappear не
        // срабатывает, и карточка продолжала опрос (трек 8 с) и держала второй WebSocket рядом с чатом.
        // Открылась — пауза; закрылась — перечитываем и возобновляем, если экран виден.
        .onReceive(NavCoordinator.shared.$chatOrderId) { cid in
            chatCovered(cid == id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .ymOrderRepeatAsked)) { n in
            guard (n.object as? Int) == id, visible, vm.order != nil, OrderRepeatIntent.take(id) else { return }
            Task { await vm.repeatOrder(cart: cart) }
        }
        .onChange(of: courierCoord?.latitude) { _ in recenter() }
        // Диалог подтверждения отмены заказа.
        .alert("Отменить заказ?", isPresented: $showCancelAlert) {
            Button("Не сейчас", role: .cancel) {}
            Button("Отменить заказ", role: .destructive) { Task { await vm.cancel() } }
        } message: {
            Text(cancelAlertText)
        }
        // Ссылка YooKassa — открываем во внешнем браузере (SafariView-эквивалент).
        .sheet(item: $vm.payLink, onDismiss: { vm.startPaymentRefresh() }) { link in SafariSheet(url: link.url) }
        // Тост-результат действия (отмена / оплата / отзыв / NPS).
        .overlay(alignment: .bottom) { toastOverlay }
    }

    @State private var showCancelAlert = false
    @Environment(\.scenePhase) private var scenePhase
    /// Экран заказа виден (для перечитывания при возврате из фона).
    @State private var visible = false

    /// Круг Ц: шторка чата этого заказа открылась (covered) или закрылась.
    private func chatCovered(_ covered: Bool) {
        if covered { vm.trackingSuspended = true; vm.pauseTracking(); return }
        guard vm.trackingSuspended else { return }
        vm.trackingSuspended = false
        guard visible, vm.order != nil else { return }
        Task { await vm.reload(coalesce: true); if visible { vm.startTrackingIfActive() } }
    }
    /// Круг Х: последний объявленный статус (первую загрузку не объявляем).
    @State private var announcedStatus: String?
    @State private var reviewRating = 5
    @State private var reviewText = ""
    @State private var reviewFood = 0
    @State private var reviewDelivery = 0
    @State private var reviewService = 0
    @State private var reviewPhotos: [ReviewPhoto] = []
    @StateObject private var reviewExtras = ReviewExtras()   // П-72 п.5: видео и «понравилось» по блюдам
    @State private var npsScore = -1

    /// Сервер прислал имя или телефон курьера (только пока заказ в пути).
    private var courierKnown: Bool {
        let n = (vm.track?.courierName ?? "").trimmingCharacters(in: .whitespaces)
        let p = (vm.track?.courierPhone ?? "").trimmingCharacters(in: .whitespaces)
        return !n.isEmpty || !p.isEmpty
    }

    /// «Заведение · 20.09.2026 14:05» — как шапка детали заказа на Android.
    private func headerLine(_ o: OrderDetail) -> String? {
        var parts: [String] = []
        if let s = o.shopName?.trimmingCharacters(in: .whitespaces), !s.isEmpty { parts.append(s) }
        let d = DateFmt.short(o.createdAt)
        if !d.isEmpty { parts.append(d) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Круг Д (promo №8): что вернётся при отмене — баллы и промокод.
    private var cancelAlertText: String {
        var s = "Заказ №\(navNumber) будет отменён."
        if let o = vm.order {
            let hasPoints = (o.pointsSpent ?? 0) > 0
            let hasPromo = !(o.promoCode ?? "").isEmpty
            if hasPoints && hasPromo { s += " Баллы и промокод вернутся." }
            else if hasPoints { s += " Списанные баллы вернутся на счёт заведения." }
            else if hasPromo { s += " Промокод вернётся." }
        }
        return s + " Действие необратимо."
    }

    private var navNumber: String {
        if let n = vm.order?.dailyNumber { return "\(n)" }
        return "\(id)"
    }

    // MARK: Доступность действий по реальным статусам (сверено с OrderFlow/Android)

    /// Отмена: только ранние шаги (new/accepted) — до готовки/доставки; не для done/cancelled.
    /// П-25 №4: только точные коды сервера (незнакомый статус — без «Отменить»)
    /// и пока деньги не приняты. Бронь жилья отменяется по своим правилам
    /// (удержание) — в «Мои поездки», здесь кнопки нет.
    private func canCancel(_ o: OrderDetail) -> Bool {
        let st = (o.status ?? "").lowercased()
        guard st == "new" || st == "accepted" else { return false }
        if (o.paymentStatus ?? "").lowercased() == "paid" { return false }
        return o.shopType != "lodging"
    }

    /// Бронь жилья ещё можно отменить, но не отсюда — подсказка, куда идти.
    /// А115: гость уже заехал/выехал или бронь закрыта (stay.status) — подсказки нет.
    private func lodgingCancelHint(_ o: OrderDetail) -> Bool {
        guard o.shopType == "lodging" else { return false }
        if let sc = o.stay?.statusCode, ["checked_in", "checked_out", "cancelled", "canceled", "no_show"].contains(sc) {
            return false
        }
        let st = (o.status ?? "").lowercased()
        return st == "new" || st == "accepted"
    }

    /// А115 (П-60 №8): статус самой брони жилья (stay.status); nil — не бронь,
    /// старый сервер или статус без своей подписи (pending).
    private func stayCode(_ o: OrderDetail) -> String? {
        guard let sc = o.stay?.statusCode, OrderStatus.stayLabel(sc) != nil else { return nil }
        return sc
    }

    /// А115: статус брони поверх статуса заказа — какой шаг показать текущим и
    /// его подпись. 1:1 с Android (OrderStatus.lodgingStay): мгновенная бронь уже
    /// confirmed, а заказ ещё new — «Подтверждена»; заселение — «Заселены»;
    /// выезд — шаг «завершена» («Выехали»); отмена и незаезд — отменённый заказ,
    /// а при удержании (заказ закрыт выполненным) — последний шаг. nil — как раньше.
    private func stayOverride(_ o: OrderDetail) -> (status: String, title: String)? {
        guard let sc = stayCode(o), let label = OrderStatus.stayLabel(sc) else { return nil }
        let st = OrderFlow.normalize(o.status)
        switch sc {
        case "confirmed":   return st == "new" ? ("accepted", label) : nil
        case "checked_in":  return (st == "new" || st == "accepted") ? ("accepted", label) : nil
        case "checked_out": return st != "cancelled" ? ("done", label) : nil
        case "cancelled", "canceled", "no_show":
            return (st == "done" ? "done" : "cancelled", label)
        default:            return nil
        }
    }

    /// Статус для ленты и таймлайна (с учётом брони, см. stayOverride).
    private func shownStatus(_ o: OrderDetail) -> String? {
        stayOverride(o)?.status ?? o.status
    }

    /// А115: подпись текущего шага по статусу брони; nil — как раньше.
    private func stayStepTitle(_ key: String, o: OrderDetail) -> String? {
        guard let ov = stayOverride(o), ov.status == key else { return nil }
        return ov.title
    }

    /// А63: текст клиента к записи (без пробелов по краям); пусто — nil.
    private func clientNote(_ o: OrderDetail) -> String? {
        guard let c = o.clientComment?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty else { return nil }
        return c
    }

    private func clientNoteCard(_ note: String) -> some View {
        VStack(alignment: .leading, spacing: YMSpace.xs) {
            // Нейтрально: у брони приставки или зала мастера нет.
            Text("Ваш комментарий").font(YMFont.headline).foregroundStyle(YMColor.text)
            Text(note).font(YMFont.body).foregroundStyle(YMColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.lg)
        .ymCard(radius: YMForm.cardRadius)
    }

    /// Онлайн-оплата: тип оплаты online, заказ не отменён/не завершён.
    /// В контракте OrderDetail нет payment_status → показываем для активного online-заказа
    /// (сервер повторную оплату оплаченного заказа отклонит; UI аддитивен).
    private func canPay(_ o: OrderDetail) -> Bool {
        let pt = (o.paymentType ?? "").lowercased()
        // Только онлайн-оплата. «card_courier» — картой при получении: раньше
        // contains("card") показывал на таких заказах кнопку онлайн-оплаты.
        let isOnline = pt == "online" || pt == "online_card"
        // paid — уже оплачен; refunded — деньги возвращены: повторную оплату не предлагаем.
        let ps = (o.paymentStatus ?? "").lowercased()
        let paid = ps == "paid" || ps == "refunded"
        // Только активный заказ: у выполненного/отменённого плашка «Оплатить» бессмысленна.
        guard !paid, OrderFlow.isActive(o.status) else { return false }
        // Сервер прислал явный флаг can_pay_online — он главнее догадки по payment_type
        // (онлайн-оплата заказов на сервере сейчас закрыта: pay-online отвечает 409).
        if let can = o.canPayOnline { return can }
        return isOnline
    }

    /// Отзыв/NPS: только для доставленного заказа.
    private func canReview(_ o: OrderDetail) -> Bool { OrderFlow.isDone(o.status) }

    /// П-23.1: блок отзыва. Сервер прислал can_review — верим ему (отзыв уже
    /// есть → блока нет); поля нет (старый сервер) — прежняя логика по статусу.
    /// Только что отправленный или «уже оставлен» (409) — блок с итогом.
    private func showReviewCard(_ o: OrderDetail) -> Bool {
        if vm.reviewSent || vm.reviewAlready { return true }
        // Паритет с Android: отзыв уже оставлен (has_review) — у выполненного
        // заказа блок остаётся со «Спасибо за отзыв!», а не пропадает молча.
        if reviewThanks(o) && canReview(o) { return true }
        if let c = o.canReview { return c }
        return canReview(o)
    }

    /// Сервер: отзыв есть, новый оставить нельзя (has_review без can_review).
    private func reviewThanks(_ o: OrderDetail) -> Bool {
        o.hasReview == true && o.canReview != true
    }

    /// П-24 №2 (А62): форма NPS — у завершённого заказа, пока оценки нет
    /// (has_nps). Только что отправили — блок со «Спасибо». Старый сервер без
    /// has_nps — как раньше, по статусу.
    private func showNpsCard(_ o: OrderDetail) -> Bool {
        if vm.npsSent { return true }
        return canReview(o) && o.hasNps != true
    }

    @ViewBuilder private var toastOverlay: some View {
        if let msg = vm.toast {
            Text(msg)
                .font(YMFont.subhead).foregroundStyle(YMColor.text)
                .padding(.horizontal, YMSpace.lg).padding(.vertical, YMSpace.sm)
                .background(YMColor.surface2, in: Capsule())
                .overlay(Capsule().strokeBorder(YMColor.hairline, lineWidth: 1))
                .padding(.bottom, YMSpace.xxxl)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                // Таймер на КАЖДОЕ сообщение: раньше таймер первого тоста гасил
                // следующий, пришедший раньше чем через 2 с («Заказ отменён» и т.п.).
                .task(id: msg) {
                    try? await Task.sleep(nanoseconds: toastNanos(msg))
                    if !Task.isCancelled { vm.toast = nil }
                }
        }
    }

    private var navTitle: String {
        if let n = vm.order?.dailyNumber { return "Заказ №\(n)" }
        return "Заказ №\(id)"
    }

    private func recenter() {
        guard let c = courierCoord, CLLocationCoordinate2DIsValid(c) else { return }
        // Сглаживание маркера (как в старом TrackView): плавно двигаем центр между опросами.
        withAnimation(.easeInOut(duration: 1.0)) { region.center = c }
    }

    // MARK: Карта с золотым пином курьера

    private var mapCard: some View {
        ZStack {
            Map(coordinateRegion: $region,
                annotationItems: courierCoord.map { [CourierPoint(coordinate: $0)] } ?? []) { p in
                MapAnnotation(coordinate: p.coordinate) {
                    CourierPin()   // золотой пульсирующий пин — единый визуальный язык
                }
            }
            .allowsHitTesting(false)
        }
        .frame(height: 200)
        .clipShape(RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous)
            .strokeBorder(YMColor.hairline, lineWidth: 1))
    }

    // MARK: Плашка курьера

    private var courierPlate: some View {
        HStack(spacing: YMSpace.md) {
            LogoBadge(url: nil,
                      letter: (vm.track?.courierName ?? "К").prefix(1).uppercased(),
                      size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text("Курьер · \(vm.track?.courierName ?? "в пути")")
                    .font(YMFont.headline).foregroundStyle(YMColor.text)
                if let car = vm.track?.courierCar {
                    Text(car).font(YMFont.subhead).foregroundStyle(YMColor.muted)
                }
                HStack(spacing: 6) {
                    StatusDot(color: YMColor.accent, pulsing: true, size: 6)
                    Text(etaLine).font(YMFont.subhead).foregroundStyle(YMColor.accent)
                }
                if vm.trackStale {
                    Text("Позиция обновлялась давно")
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
            }
            Spacer(minLength: 8)
            if let phone = vm.track?.courierPhone, !phone.isEmpty {
                Button {
                    Haptics.light()
                    if let url = URL(string: "tel://\(phone.filter { $0.isNumber || $0 == "+" })") {
                        UIApplication.shared.open(url, options: [:], completionHandler: nil)
                    }
                } label: {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(YMColor.onAccent)
                        .frame(width: 44, height: 44)
                        .background(YMColor.accent, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Позвонить курьеру")
            }
        }
        .padding(YMSpace.lg)
        .ymCard(radius: YMForm.cardRadius)
    }

    private var etaLine: String {
        let mins = vm.track?.etaMinutes
        // Подпись сервера — только если трек не ушёл вперёд статуса карточки.
        let st = vm.track?.status ?? vm.order?.status
        let base = OrderStatus.label(st, shopType: vm.order?.shopType,
                                     title: st == vm.order?.status ? vm.order?.statusTitle : nil,
                                     deliveryType: vm.order?.deliveryType)
        // Позиция давно не обновлялась — старое «N мин до вас» не обещаем.
        if let m = mins, m > 0, !vm.trackStale { return "\(base) · \(m) мин до вас" }
        return base
    }

    /// П-94: подпись «Будет готов к ЧЧ:ММ». Пусто — нет ready_at, предзаказ, отмена или заказ уже готов.
    private func readyAtLabel(_ o: OrderDetail) -> String? {
        if OrderFlow.isCancelled(shownStatus(o)) || DateFmt.preorder(o.preorderAt) != nil { return nil }
        let idx = OrderFlow.stepIndex(shownStatus(o))
        guard idx >= 0, idx < 3 else { return nil }
        let t = DateFmt.time(o.readyAt)
        return t.isEmpty ? nil : "Будет готов к \(t)"
    }

    /// Круг И: причина отмены для покупателя — только cancel_reason_public (cancel_reason на старом сервере — внутренняя пометка продавца); пусто — nil.
    private func cancelReasonText(_ o: OrderDetail) -> String? {
        if let t = o.cancelReasonPublic?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        return nil
    }

    // MARK: Таймлайн статусов

    private func timelineCard(_ o: OrderDetail) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Статус заказа")
                .font(YMFont.title3).foregroundStyle(YMColor.text)
                .padding(.bottom, YMSpace.md)

            // Золотая живая лента-резюме над таймлайном (единый язык со списком).
            GoldStatusRibbon(progress: OrderFlow.progress(shownStatus(o), shopType: o.shopType),
                             pulsing: OrderFlow.isEnRoute(o.status),
                             cancelled: OrderFlow.isCancelled(shownStatus(o)))
                .padding(.bottom, YMSpace.lg)

            // Предзаказ (П-24 №7): время, к которому готовить/доставить. ETA у
            // такого заказа сервер не считает — показываем это время.
            if !OrderFlow.isCancelled(o.status), let pre = DateFmt.preorder(o.preorderAt) {
                Label("Ко времени: \(pre)", systemImage: "clock.fill")
                    .font(YMFont.headline)
                    .foregroundStyle(YMColor.accent)
                    .labelStyle(.titleAndIcon)
                    .padding(.bottom, YMSpace.md)
            }

            // П-94: «Будет готов к 14:30» — пока заказ не готов; у предзаказа показано «Ко времени».
            if let ready = readyAtLabel(o) {
                Label(ready, systemImage: "clock")
                    .font(YMFont.headline)
                    .foregroundStyle(YMColor.accent)
                    .labelStyle(.titleAndIcon)
                    .padding(.bottom, YMSpace.md)
            }

            if OrderFlow.isCancelled(shownStatus(o)) {
                HStack(spacing: YMSpace.sm) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(YMColor.statusCancel)
                        .accessibilityHidden(true)
                    // А115: бронь, отмеченная «Незаезд», — так и пишем.
                    Text(stayCode(o) == "no_show" ? "Незаезд"
                         : (o.shopType == "lodging" ? "Бронь отменена" : (o.shopType == "service" ? "Запись отменена" : "Заказ отменён")))
                        .font(YMFont.headline).foregroundStyle(YMColor.statusCancel)
                }
                if let reason = cancelReasonText(o) {
                    Text("Причина: \(reason)")
                        .font(YMFont.callout).foregroundStyle(YMColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, YMSpace.sm)
                }
            } else {
                let current = OrderFlow.stepIndex(shownStatus(o))
                // П-25 №4: незнакомый код статуса — подпись сервера (status_title),
                // иначе все шаги серые и непонятно, что с заказом.
                if current < 0, let t = o.statusTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                    Text(t).font(YMFont.headline).foregroundStyle(YMColor.text)
                        .padding(.bottom, YMSpace.sm)
                }
                // Самовывоз и заказ за столиком в путь не уходят: шаг «Курьер в пути»
                // у них лишний (если заказ вдруг в нём — показываем).
                let dt = o.deliveryType ?? ""
                let noCourier = !dt.isEmpty && dt != "delivery" && current != 4
                ForEach(visibleSteps(o, noCourier: noCourier), id: \.offset) { idx, key in
                    TimelineRow(
                        title: stepTitle(key, o: o, noCourier: noCourier),
                        time: stepTime(idx: idx, current: current, o: o),
                        state: idx < current ? .done : (idx == current ? .active : .todo),
                        isLast: idx == OrderFlow.steps.count - 1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.lg)
        .ymCard(radius: YMForm.cardRadius)
    }

    /// Шаги таймлайна с их номером в OrderFlow.steps (номер нужен для времени и
    /// состояния шага). Без «Курьер в пути» у самовывоза; у брони жилья (А64) —
    /// только new → accepted → done.
    private func visibleSteps(_ o: OrderDetail, noCourier: Bool) -> [(offset: Int, element: String)] {
        var out: [(offset: Int, element: String)] = []
        for (i, key) in OrderFlow.steps.enumerated() {
            if noCourier && key == "in_delivery" { continue }
            if OrderFlow.isLodgingSkipped(key, shopType: o.shopType) { continue }
            out.append((offset: i, element: key))
        }
        return out
    }

    /// Подпись шага: серверная из status_timeline (словами типа организации),
    /// иначе свой словарь. Самовывоз — «Выполнен», а не «Доставлен».
    private func stepTitle(_ key: String, o: OrderDetail, noCourier: Bool) -> String {
        // А115: статус самой брони важнее подписи статуса заказа.
        if let t = stayStepTitle(key, o: o) { return t }
        if let t = o.statusTimeline?.step(key)?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        // А64: бронь жилья — свои слова («Завершена», а не «Выполнен»).
        if o.shopType == "lodging" { return OrderFlow.stepTitle(key, shopType: "lodging") }
        // А107: шага ещё нет в status_timeline (или старый сервер) — у самовывоза
        // и «в зале» те же слова, что у сервера («Выдаётся» / «Выдан»).
        if OrderStatus.isHandover(shopType: o.shopType, deliveryType: o.deliveryType),
           let h = OrderStatus.handoverLabel(key) { return h }
        if noCourier, key == "done", vm.order?.shopType != "service" { return "Выполнен" }
        return OrderFlow.stepTitle(key, shopType: vm.order?.shopType)
    }

    /// Подпись времени шага: время перехода от сервера; для оформления — createdAt;
    /// для активного — «сейчас»; для будущего — ETA (если есть).
    private func stepTime(idx: Int, current: Int, o: OrderDetail) -> String {
        // Время перехода, если сервер его прислал (status_timeline[].at).
        if idx < OrderFlow.steps.count, idx <= current,
           let at = o.statusTimeline?.step(OrderFlow.steps[idx])?.at {
            let t = DateFmt.time(at)
            if !t.isEmpty { return t }
        }
        if idx == 0 { return DateFmt.time(o.createdAt) }
        if idx == current { return "сейчас" }
        // Предзаказ: «ожидается ~N мин» не показываем — заказ ко времени.
        if idx == OrderFlow.steps.count - 1, DateFmt.preorder(o.preorderAt) == nil,
           let m = vm.track?.etaMinutes, m > 0, current < idx {
            return "ожидается ~\(m) мин"
        }
        return ""
    }

    // MARK: Состав + суммы

    private func itemsCard(_ o: OrderDetail) -> some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            Text("Состав").font(YMFont.title3).foregroundStyle(YMColor.text)
                .padding(.bottom, YMSpace.xs)
            ForEach(o.items ?? []) { it in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: YMSpace.sm) {
                        Text(qtyLabel(it))
                            .ymFont(14, weight: .heavy).foregroundStyle(YMColor.accent)
                        Text(it.name ?? "—").font(YMFont.body).foregroundStyle(YMColor.text)
                        Spacer(minLength: 8)
                        // Справа — сумма строки (как в чеке), под ней мелко цена единицы:
                        // раньше стояла цена единицы, и «2× Пицца» не складывались в «Товары».
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(Money.format(itemLineSum(it)))
                                .font(YMFont.body).foregroundStyle(YMColor.muted)
                            if let per = itemUnitNote(it) {
                                Text(per).font(YMFont.caption).foregroundStyle(YMColor.muted)
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                    OrderItemExtras(item: it)
                    if it.quantityChanged {
                        Text("изменено: было \(numText(it.qtyOrdered))\((it.unit ?? "").isEmpty ? "" : " " + (it.unit ?? ""))")
                            .font(YMFont.caption).foregroundStyle(YMColor.accent)
                    }
                }
            }
            Divider().overlay(YMColor.hairline).padding(.vertical, YMSpace.xs)
            sumRow("Товары", o.subtotal)
            if let d = o.deliveryPrice, d > 0 { sumRow("Доставка", d) }
            if let f = o.serviceFee, f > 0 { sumRow("Сервисный сбор", f) }
            if let t = o.tip, t > 0 { sumRow("Чаевые курьеру", t) }
            if let d = o.discount, d > 0 {
                sumRow(o.promoCode.map { "Скидка (\($0))" } ?? "Скидка", d, negative: true, green: true)
            }
            if let ps = o.pointsSpent, ps > 0 {
                // Круг Д (promo №8): в отменённом заказе баллы вернулись на счёт заведения.
                if OrderFlow.isCancelled(shownStatus(o)) { sumRow("Баллы возвращены", ps, green: true) }
                else { sumRow("Оплачено баллами", ps, negative: true, green: true) }
            }
            // Круг Д (promo №7): в выполненном заказе — сколько баллов начислено (кешбэк + баллы акций).
            if OrderFlow.normalize(shownStatus(o)) == "done" {
                // Как сервер: cashback_amount + (points_credited ? points_earned : 0).
                let promoPts: Decimal = o.pointsCredited == true ? (o.pointsEarned ?? 0) : 0
                let earned: Decimal = (o.cashbackAmount ?? 0) + promoPts
                if earned > 0 { sumRow("Начислено баллами", earned, green: true) }
            }
            HStack {
                Text("Итого").font(YMFont.headline).foregroundStyle(YMColor.text)
                Spacer()
                Text(Money.format(Money.parse(o.total)))
                    .ymFont(17, weight: .heavy).foregroundStyle(YMColor.text)
            }
            .padding(.top, YMSpace.xs)
            // «Сдача с …», указанная при оплате наличными (payment_note): раньше
            // клиент отправлял её, но в карточке заказа не видел.
            if let note = changeNoteText(o) {
                Text(note).font(YMFont.callout).foregroundStyle(YMColor.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.lg)
        .ymCard(radius: YMForm.cardRadius)
    }

    /// Строка про сдачу: число → «Сдача с N ₽», иной текст → «Сдача: …», пусто → nil.
    private func changeNoteText(_ o: OrderDetail) -> String? {
        // Сайт шлёт change_from и при оплате картой/СБП — сдача есть только у наличных.
        guard (o.paymentType ?? "cash").lowercased() == "cash" else { return nil }
        let raw = o.paymentNote ?? ""
        let note = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if note.isEmpty { return nil }
        let digitsOnly = note.allSatisfy { ($0.isASCII && $0.isNumber) || $0 == " " }
        // Круг Х: сумма — общим форматтером денег («5 000 ₽»), а не склейкой строки.
        if digitsOnly {
            let n = note.replacingOccurrences(of: " ", with: "")
            return "Сдача с \(Money.format(Money.parse(n)))"
        }
        return "Сдача: " + note
    }

    // ── Что изменилось в заказе ─────────────────────────────────────────────
    // Продавец мог уменьшить количество (не оказалось товара). Клиент должен
    // видеть не только новый состав, но и чем он отличается от заказанного.
    private func changesCard(_ changes: [OrderChange]) -> some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            Text("Заказ изменён").font(YMFont.title3).foregroundStyle(YMColor.text)
            Text("Продавец скорректировал состав.")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
            ForEach(changes) { ch in
                VStack(alignment: .leading, spacing: 4) {
                    Divider().overlay(YMColor.hairline)
                    HStack {
                        Text(DateFmt.short(ch.at)).font(YMFont.caption).foregroundStyle(YMColor.muted)
                        Spacer()
                        if let a = ch.actor, !a.isEmpty {
                            Text(a).font(YMFont.caption).foregroundStyle(YMColor.muted)
                        }
                    }
                    ForEach(ch.lines ?? []) { l in
                        Text(changeLineText(l))
                            .font(YMFont.body).foregroundStyle(YMColor.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let r = ch.reason, !r.isEmpty {
                        Text("Причина: \(r)").font(YMFont.caption).foregroundStyle(YMColor.muted)
                    }
                    HStack {
                        Text("Сумма заказа").font(YMFont.callout).foregroundStyle(YMColor.muted)
                        Spacer()
                        Text(Money.format(Money.parse(ch.totalBefore)) + " → " + Money.format(Money.parse(ch.totalAfter)))
                            .font(YMFont.styled(.callout, .semibold)).foregroundStyle(YMColor.text)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.lg)
        .ymCard(radius: YMForm.cardRadius)
    }

    private func changeLineText(_ l: OrderChangeLine) -> String {
        let unit = (l.unit ?? "").isEmpty ? "" : " " + (l.unit ?? "")
        let before = numText(l.qtyBefore) + unit
        let after = numText(l.qtyAfter) + unit
        let name = l.name ?? "Позиция"
        return l.op == "remove" ? "\(name) — убрано (было \(before))" : "\(name): \(before) → \(after)"
    }

    private func numText(_ v: Double?) -> String {
        let q = v ?? 0
        if q.isFinite, abs(q) < 1e15, q == q.rounded() { return String(Int(q)) }
        // Дробное — с запятой, как в русском тексте: «1,5 кг», а не «1.5 кг».
        return String(format: "%g", q).replacingOccurrences(of: ".", with: ",")
    }

    /// Сумма строки: items[].sum сервера; нет поля (старый сервер) — round(цена × кол-во, 2).
    private func itemLineSum(_ it: OrderItem) -> Decimal {
        if let s = it.sum { return s }
        return Wholesale.lineTotal(unit: it.price ?? 0, qty: it.qty ?? 1)
    }

    /// Мелкая подпись цены единицы: «по 500 ₽» или «800 ₽/кг». При количестве 1 не нужна.
    private func itemUnitNote(_ it: OrderItem) -> String? {
        let q = it.qty ?? 1
        guard q.isFinite, abs(q - 1) > 0.0005, let p = it.price else { return nil }
        let u = (it.unit ?? "").trimmingCharacters(in: .whitespaces)
        // Единица не «шт» (кг, л, м) — цена за единицу измерения: «800 ₽/кг».
        if !u.isEmpty, !u.lowercased().hasPrefix("шт") { return "\(Money.format(p))/\(u)" }
        return "по \(Money.format(p))"
    }

    private func qtyLabel(_ it: OrderItem) -> String {
        let q = it.qty ?? 1
        let n = numText(q)
        // Весовой товар — с единицей: «0,5 кг» вместо «0.5×».
        // Круг Ч: целое весовое (2.000 кг) — тоже с единицей, не «2×»; «шт» остаётся «N×».
        if let u = it.unit?.trimmingCharacters(in: .whitespaces), !u.isEmpty,
           q != q.rounded() || !u.lowercased().hasPrefix("шт") {
            return "\(n) \(u)"
        }
        return "\(n)×"
    }

    private func sumRow(_ title: String, _ value: Decimal?, negative: Bool = false, green: Bool = false) -> some View {
        HStack {
            Text(title).font(YMFont.callout).foregroundStyle(YMColor.muted)
            Spacer()
            Text((negative ? "−" : "") + Money.format(Money.parse(value)))
                .font(YMFont.callout)
                .foregroundStyle(green ? YMColor.statusDone : YMColor.muted)
        }
    }

    // MARK: Баннер онлайн-оплаты

    private func payCard(_ o: OrderDetail) -> some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            Text("Заказ не оплачен").font(YMFont.headline).foregroundStyle(YMColor.text)
            Text("К оплате: \(Money.format(Money.parse(o.total)))")
                .font(YMFont.callout).foregroundStyle(YMColor.muted)
            Button {
                Task { await vm.payOnline() }
            } label: {
                HStack {
                    if vm.actionBusy { ProgressView().tint(YMColor.onAccent) }
                    else if vm.checkingPayment { Text("Проверяем оплату…") }
                    else { Label("Оплатить онлайн", systemImage: "creditcard.fill") }
                }
            }
            .buttonStyle(YMPrimaryButtonStyle())
            .disabled(vm.actionBusy || vm.checkingPayment)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.lg)
        .ymCard(radius: YMForm.cardRadius)
        .overlay(RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous)
            .strokeBorder(YMColor.accent.opacity(0.35), lineWidth: 1))
    }

    // MARK: Блок отзыва (звёзды 1–5 + комментарий)

    private func reviewCard(_ o: OrderDetail) -> some View {
        VStack(alignment: .leading, spacing: YMSpace.md) {
            Text("Оцените заказ").font(YMFont.title3).foregroundStyle(YMColor.text)
            if vm.reviewSent || reviewThanks(o) {
                Text("Спасибо за отзыв!").font(YMFont.body).foregroundStyle(YMColor.muted)
            } else if vm.reviewAlready {
                // П-23.1: 409 — форму больше не показываем.
                Text("Отзыв уже оставлен").font(YMFont.body).foregroundStyle(YMColor.muted)
            } else {
                HStack(spacing: YMSpace.sm) {
                    ForEach(1...5, id: \.self) { i in
                        Image(systemName: i <= reviewRating ? "star.fill" : "star")
                            .font(.system(size: 28))
                            .foregroundStyle(i <= reviewRating ? YMColor.accent : YMColor.muted)
                            .onTapGesture { Haptics.light(); reviewRating = i }
                            .accessibilityLabel("Общая оценка: \(i) из 5")
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAddTraits(i == reviewRating ? .isSelected : [])
                    }
                }
                // Раздельные оценки — необязательные, повторное нажатие снимает.
                let st = (o.shopType ?? "").trimmingCharacters(in: .whitespaces).lowercased()
                let foodLabel = st == "shop" ? "Товары" : (st.isEmpty ? "Еда и товары" : "Еда")
                let hasDelivery = (o.deliveryType ?? "").trimmingCharacters(in: .whitespaces).lowercased() == "delivery"
                VStack(alignment: .leading, spacing: YMSpace.xs) {
                    reviewPartRow(foodLabel, $reviewFood)
                    if hasDelivery { reviewPartRow("Доставка", $reviewDelivery) }
                    reviewPartRow("Сервис", $reviewService)
                }
                TextField("Комментарий (необязательно)", text: $reviewText, axis: .vertical)
                    .lineLimit(2...5)
                    // Отзыв сервер хранит до 2000 символов и лишнее режет молча
                    // (POST api/v1/reviews, api_v1.php).
                    .ymMaxLength($reviewText, 2000)
                    .font(YMFont.body).foregroundStyle(YMColor.text)
                    .padding(YMSpace.md)
                    .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                        .strokeBorder(YMColor.hairline, lineWidth: 1))
                reviewRewardHint(o)
                ReviewPhotosField(photos: $reviewPhotos, busy: vm.actionBusy) {
                    Haptics.warning(); vm.toast = "Одно фото не удалось прочитать"
                }
                ReviewExtrasField(extras: reviewExtras,
                                  dishes: reviewDishes(o),
                                  busy: vm.actionBusy || reviewExtras.uploading)
                if let rewardLabel = ReviewRewardText.label(points: o.reviewRewardPoints, minLen: o.reviewRewardMinLen) {
                    Text(rewardLabel)
                        .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                }
                Button {
                    Task {
                        await vm.sendReview(rating: reviewRating, food: reviewFood, delivery: reviewDelivery,
                                            service: reviewService, text: reviewText, photos: reviewPhotos, extras: reviewExtras)
                    }
                } label: {
                    HStack(spacing: YMSpace.sm) {
                        if vm.actionBusy { ProgressView().tint(YMColor.onAccent); Text("Отправляем…") }
                        else { Text("Отправить отзыв") }
                    }
                }
                .buttonStyle(YMPrimaryButtonStyle())
                // Пока видео грузится, отзыв не отправляем: иначе он уйдёт без видео
                // (в запрос попадают только уже загруженные mediaIds) — как Android.
                .disabled(vm.actionBusy || reviewExtras.uploading)
                if reviewExtras.uploading {
                    Text("Дождитесь загрузки видео")
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
                Text("Отзыв появится после проверки модератором")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.lg)
        .ymCard(radius: YMForm.cardRadius)
    }

    /// Живой счётчик символов под полем отзыва (только если за отзыв есть баллы). Отправку не блокирует.
    @ViewBuilder
    private func reviewRewardHint(_ o: OrderDetail) -> some View {
        if let hint = ReviewRewardText.counter(points: o.reviewRewardPoints, minLen: o.reviewRewardMinLen, text: reviewText) {
            Text(hint).font(YMFont.caption).foregroundStyle(YMColor.muted)
        }
    }

    /// Блюда заказа для «понравилось» (без повторов по product_id).
    private func reviewDishes(_ o: OrderDetail) -> [(id: Int, name: String)] {
        var seen = Set<Int>()
        return (o.items ?? []).compactMap { it in
            guard let pid = it.productId, pid > 0, !seen.contains(pid) else { return nil }
            seen.insert(pid)
            return (id: pid, name: (it.name?.isEmpty == false ? it.name! : "Блюдо"))
        }
    }

    private func reviewPartRow(_ label: String, _ value: Binding<Int>) -> some View {
        HStack(spacing: YMSpace.md) {
            Text(label).font(YMFont.callout).foregroundStyle(YMColor.text)
                .frame(width: 110, alignment: .leading)
            ReviewStarsRow(label: label, value: value, size: 22, disabled: vm.actionBusy)
        }
    }

    // MARK: Блок NPS (0–10, опционально)

    private func npsCard(_ o: OrderDetail) -> some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            Text("Оцените сервис").font(YMFont.title3).foregroundStyle(YMColor.text)
            Text("Насколько вероятно, что порекомендуете нас? (0–10)")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
            if vm.npsSent {
                Text("Спасибо за оценку!").font(YMFont.body).foregroundStyle(YMColor.muted)
                    .padding(.top, YMSpace.xs)
            } else {
                HStack(spacing: 6) {
                    ForEach(0...10, id: \.self) { i in
                        let on = npsScore == i
                        Button { Haptics.light(); npsScore = i } label: {
                            Text("\(i)")
                                .font(.custom(YMFont.golosName(.bold), fixedSize: 13))
                                .foregroundStyle(on ? YMColor.onAccent : YMColor.text)
                                .frame(maxWidth: .infinity, minHeight: 34)
                                .background(on ? YMColor.accent : YMColor.surface2,
                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(on ? YMColor.accent : YMColor.hairline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Оценка \(i) из 10")
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                .padding(.top, YMSpace.xs)
                Button {
                    Task { await vm.sendNps(score: npsScore, comment: "") }
                } label: {
                    Text("Отправить оценку")
                        .font(YMFont.headline)
                        .foregroundStyle(npsScore >= 0 ? YMColor.accent : YMColor.muted)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                            .strokeBorder(YMColor.accent.opacity(npsScore >= 0 ? 0.5 : 0.2), lineWidth: 1.5))
                }
                .buttonStyle(.plain)
                .disabled(vm.actionBusy || npsScore < 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.lg)
        .ymCard(radius: YMForm.cardRadius)
    }

    // MARK: Кнопки действий

    private func actionButtons(_ o: OrderDetail) -> some View {
        VStack(spacing: YMSpace.md) {
            Button {
                Haptics.light(); onChat(id)
            } label: {
                // «Чат с рестораном» писалось и у магазина, и у салона.
                Label(o.shopType == "shop" ? "Чат с магазином" : "Чат с заведением",
                      systemImage: "bubble.left.and.bubble.right.fill")
            }
            .buttonStyle(YMPrimaryButtonStyle())

            if let err = vm.reorderError {
                Text(err)
                    .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // А64: бронь жилья «повторить» как заказ нельзя (сервер отвечал
            // «позиции больше не продаются») — кнопку не показываем.
            if o.shopType != "lodging" {
                Button {
                    Task {
                        await vm.repeatOrder(cart: cart)
                        if vm.reorderDone { router.requestedTab = 2 }  // открыть корзину (таб 2; 3 — «Заказы», где мы и так)
                    }
                } label: {
                    HStack {
                        if vm.reorderInFlight { ProgressView().tint(YMColor.accent) }
                        else { Label("Повторить заказ", systemImage: "arrow.clockwise") }
                    }
                    .font(YMFont.headline).foregroundStyle(YMColor.accent)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                        .strokeBorder(YMColor.accent.opacity(0.4), lineWidth: 1.5))
                }
                .buttonStyle(.plain)
                .disabled(vm.reorderInFlight)
                // Списки покупок: у выполненного заказа — «Сохранить как список» рядом с «Повторить».
                if (o.status ?? "").lowercased() == "done" { SaveOrderAsListButton(orderId: id) }
            }

            if lodgingCancelHint(o) {
                Text("Отменить бронь можно в разделе «Мои поездки» — там видны условия отмены.")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            // «Отменить заказ» — только для ранних статусов, сдержанный красный контур + подтверждение.
            if canCancel(o) {
                Button {
                    Haptics.light(); showCancelAlert = true
                } label: {
                    HStack {
                        if vm.actionBusy { ProgressView().tint(YMColor.statusCancel) }
                        else { Text("Отменить заказ") }
                    }
                    .font(YMFont.headline).foregroundStyle(YMColor.statusCancel)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                        .strokeBorder(YMColor.statusCancel.opacity(0.55), lineWidth: 1.5))
                }
                .buttonStyle(.plain)
                .disabled(vm.actionBusy)
            }
        }
        // Корзина занята другим заведением: спрашиваем, как в карточке товара,
        // вместо молчаливой подмены состава. Алерт висит на ЭТОЙ вложенной вью,
        // а не на общем ScrollView: два одноимённых презентационных модификатора
        // на одной вью — известный способ получить «диалог не открывается».
        // Корзина того же заведения не пуста — «Добавить к корзине» / «Заменить корзину»
        // (раньше набранное молча заменялось). Один алерт на оба случая (см. выше).
        .alert(vm.reorderAskSameShop ? "В корзине уже есть товары" : "Очистить корзину?", isPresented: Binding(
            // ВАЖНО: в set гасим ТОЛЬКО флаг показа. Если чистить здесь и сам
            // состав, то к моменту выполнения действия кнопки он уже пуст —
            // SwiftUI сначала опускает isPresented и только потом зовёт action,
            // и «Очистить и повторить» срабатывало бы вхолостую.
            get: { vm.reorderAskShown },
            set: { if !$0 { vm.reorderAskShown = false } }
        )) {
            if vm.reorderAskSameShop {
                Button("Добавить к корзине") { confirmReorder(add: true) }
                Button("Заменить корзину", role: .destructive) { confirmReorder(add: false) }
            } else {
                Button("Очистить и повторить", role: .destructive) { confirmReorder(add: false) }
            }
            Button("Отмена", role: .cancel) { vm.cancelPendingReorder() }
        } message: {
            Text(reorderAskMessage)
        }
    }

    /// Текст вопроса о корзине перед повтором заказа.
    private var reorderAskMessage: String {
        if vm.reorderAskSameShop {
            return "В корзине уже есть товары из «\(cart.shopName ?? "этого заведения")». Добавить к ним товары заказа или заменить корзину?"
        }
        return "В корзине заказ из «\(cart.shopName ?? "другого заведения")». Повтор заменит его на заказ из «\(vm.conflictShopName ?? "этого заведения")»."
    }

    /// Ответ на вопрос о корзине: применить повтор и, если добавилось всё, открыть корзину.
    private func confirmReorder(add: Bool) {
        vm.confirmPendingReorder(cart: cart, add: add)
        if vm.reorderDone { router.requestedTab = 2 }
    }

    private var emptyBox: some View {
        VStack(spacing: YMSpace.md) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 40)).foregroundStyle(YMColor.muted)
            Text("Заказ не найден").font(YMFont.title3).foregroundStyle(YMColor.text)
        }
        .frame(maxWidth: .infinity).padding(.top, 80)
    }
}

// MARK: - TimelineRow (кружки шагов + соединительная линия)

private struct TimelineRow: View {
    enum StepState { case done, active, todo }
    let title: String
    let time: String
    let state: StepState
    let isLast: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        HStack(alignment: .top, spacing: YMSpace.md) {
            VStack(spacing: 0) {
                circle
                if !isLast {
                    Rectangle()
                        .fill(state == .done ? YMColor.accent : YMColor.hairline)
                        .frame(width: 2, height: 34)
                }
            }
            .accessibilityHidden(true)   // кружок/галочка — состояние говорит accessibilityValue
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.custom(YMFont.golosName(state == .todo ? .regular : .semibold), fixedSize: 15))
                    .foregroundStyle(state == .todo ? YMColor.muted : YMColor.text)
                if !time.isEmpty {
                    Text(time).font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
            }
            .padding(.top, 3)
            Spacer(minLength: 0)
        }
        // VoiceOver: шаг одной строкой + состояние («выполнено» / «сейчас» / «ещё впереди») —
        // иначе пройденный и текущий шаг отличаются только цветом кружка.
        .accessibilityElement(children: .combine)
        .accessibilityValue(stateSpoken)
        .onAppear {
            guard state == .active, !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) { pulse = true }
        }
    }

    private var stateSpoken: String {
        switch state {
        case .done: return "выполнено"
        case .active: return "сейчас"
        case .todo: return "ещё впереди"
        }
    }

    @ViewBuilder private var circle: some View {
        switch state {
        case .done:
            ZStack {
                Circle().fill(YMColor.accent)
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .heavy)).foregroundStyle(YMColor.onAccent)
            }
            .frame(width: 26, height: 26)
        case .active:
            ZStack {
                Circle().fill(YMColor.accent.opacity(0.15))
                Circle().strokeBorder(YMColor.accent, lineWidth: 2)
                Circle().fill(YMColor.accent).frame(width: 9, height: 9)
            }
            .frame(width: 26, height: 26)
            .shadow(color: (pulse && !reduceMotion) ? YMPalette.gold.opacity(0.5) : .clear,
                    radius: pulse ? 8 : 0)
            .scaleEffect((pulse && !reduceMotion) ? 1.06 : 1)
        case .todo:
            Circle()
                .fill(YMColor.surface2)
                .overlay(Circle().strokeBorder(YMColor.hairline, lineWidth: 1))
                .frame(width: 26, height: 26)
        }
    }
}

// MARK: - CourierPin (золотой пульсирующий пин курьера)

/// Пин курьера на карте — золотой, с мягко пульсирующим кольцом (тот же язык, что лента/точка).
/// Деградирует при Reduce Motion в статичный пин.
struct CourierPin: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        ZStack {
            if !reduceMotion {
                Circle()
                    .fill(YMPalette.gold.opacity(pulse ? 0 : 0.35))
                    .frame(width: pulse ? 46 : 18, height: pulse ? 46 : 18)
            }
            Circle().fill(YMColor.bg).frame(width: 26, height: 26)
            Circle().fill(YMColor.accent).frame(width: 20, height: 20)
            Image(systemName: "bicycle")
                .font(.system(size: 10, weight: .heavy)).foregroundStyle(YMColor.onAccent)
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 1.8).repeatForever(autoreverses: false)) { pulse = true }
        }
        .accessibilityLabel("Курьер на карте")
    }
}

// MARK: - SafariSheet (встроенный браузер для оплаты YooKassa)

/// Открывает confirmation_url YooKassa во встроенном SFSafariViewController —
/// пользователь не теряет приложение (как в старом клиенте PayLink).
struct SafariSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        // SFSafariViewController падает на ссылке не http(s); оплата — только https (http по открытой сети не открываем встроенно).
        let scheme = url.scheme?.lowercased() ?? ""
        let safe = scheme == "https" ? url : (URL(string: API.base) ?? url)
        let c = SFSafariViewController(url: safe)
        c.preferredControlTintColor = UIColor(YMColor.accent)
        return c
    }
    func updateUIViewController(_ vc: SFSafariViewController, context: Context) {}
}
