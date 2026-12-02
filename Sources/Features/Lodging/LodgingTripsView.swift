import SwiftUI

/*
 ============================================================================
  «Мои поездки» — брони жилья клиента.

  Отдельный экран, а не вкладка в «Заказах»: бронь жилья технически ЯВЛЯЕТСЯ
  заказом (так устроена финансовая модель — orders + комиссии + кошелёк), но
  человеку от неё нужны даты, адрес и время заезда, а не состав заказа.
 ============================================================================
 */

@MainActor
final class LodgingTripsVM: ObservableObject {
    @Published var trips: [LodgingTrip] = []
    @Published var loading = true
    @Published var message: String?
    @Published var cancelling = false
    /// Ошибка загрузки. Раньше без сети писали «Поездок пока нет», а неудачное
    /// обновление жестом стирало уже показанный список.
    @Published var loadError: String?

    /// А1434: постраничная подгрузка. Есть ли ещё страница — по meta.has_more (нет meta — нет «ещё»).
    @Published var hasMore = false
    @Published var loadingMore = false
    @Published var moreFailed = false
    private var page = 1
    /// Счётчик обновлений: поздний ответ догрузки после обновления списка отбрасывается.
    private var epoch = 0
    private let perPage = 100   // максимум сервера — как до постраничной загрузки (без параметров отдавал до 100)

    /// full: первый показ, «потяни-обнови», после отмены — всё заново с первой страницы.
    /// Не full (возврат на экран) и поездки уже показаны — тихо: первая страница сливается сверху,
    /// догруженное и «Показать ещё» не сбрасываются, крутилки нет.
    func load(full: Bool = true) async {
        let silent = !full && !trips.isEmpty
        if !silent { loading = true }
        epoch += 1
        let my = epoch
        loadingMore = false
        // Отмена обновления жестом раньше опустошала список поездок (try? → []).
        do {
            let p = try await API.shared.lodgingTripsPage(page: 1, perPage: perPage)
            guard my == epoch else { return }
            if silent {
                let ids = Set(p.items.map(\.identifier))
                trips = p.items + trips.filter { !ids.contains($0.identifier) }
            } else {
                trips = p.items
                page = 1
                hasMore = p.hasMore && !p.items.isEmpty
                moreFailed = false
            }
            loadError = nil
        } catch is CancellationError {
        } catch {
            if my == epoch { loadError = (error as? LocalizedError)?.errorDescription ?? "Не удалось загрузить поездки" }
        }
        if my == epoch { loading = false }
    }

    /// Следующая страница; сбой не стирает уже показанное, а даёт повторить.
    func loadMore() async {
        guard hasMore, !loadingMore, !loading else { return }
        loadingMore = true; moreFailed = false
        let my = epoch
        let next = page + 1
        do {
            let p = try await API.shared.lodgingTripsPage(page: next, perPage: perPage)
            guard my == epoch else { return }
            let known = Set(trips.map(\.identifier))
            trips += p.items.filter { !known.contains($0.identifier) }
            page = next
            hasMore = p.hasMore && !p.items.isEmpty
        } catch {
            if my == epoch, !(error is CancellationError) { moreFailed = true }
        }
        if my == epoch { loadingMore = false }
    }

    func cancel(_ trip: LodgingTrip) async {
        guard !cancelling else { return }
        cancelling = true
        defer { cancelling = false }
        do {
            let r = try await API.shared.lodgingCancel(bookingId: trip.identifier)
            message = LodgingText.cancelResult(r)
            await load()
        } catch {
            message = error.localizedDescription
            // Повторная отмена (уже отменена с другого устройства, хозяин
            // отклонил, брони нет) — карточка устарела: перечитываем список,
            // иначе «Отменить» оставалась и снова отвечала отказом.
            if let s = (error as? APIError)?.rejectStatus, [404, 409, 422].contains(s) { await load() }
        }
    }
}

struct LodgingTripsView: View {
    @EnvironmentObject private var session: Session
    @StateObject private var vm = LodgingTripsVM()
    @Environment(\.scenePhase) private var scenePhase

    /// Бронь, для которой спрашиваем подтверждение отмены.
    @State private var toCancel: LodgingTrip?

    /// ОДНО состояние навигации на экран (см. предупреждение в HomeView).
    private enum Route: Hashable {
        case unit(String)
        case auth
    }
    @State private var route: Route?

    /// Экран сняли со стека не своей кнопкой «Назад» (долгое нажатие «Назад»,
    /// вход, закрывший себя сам) — route мог остаться «висеть», и бронь больше
    /// не открывалась (как на Главной). Сначала сбрасываем, потом идём.
    private func go(_ r: Route) {
        if route == nil { route = r; return }
        route = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { route = r }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: YMSpace.md) {
                // Обновление не прошло, а брони уже на экране: раньше сбой был
                // незаметен — человек считал статусы актуальными.
                if let e = vm.loadError, !vm.trips.isEmpty, !vm.loading {
                    Text("Не удалось обновить: " + e)
                        .font(YMFont.caption)
                        .foregroundStyle(YMColor.statusCancel)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(vm.trips) { t in
                    LodgingTripCard(
                        trip: t,
                        onOpen: {
                            if let s = t.unit?.slug, !s.isEmpty {
                                Haptics.light()
                                go(.unit(s))
                            }
                        },
                        onCancel: { if !vm.cancelling { toCancel = t } }
                    )
                }

                if vm.hasMore {
                    Button(vm.moreFailed ? "Не удалось загрузить. Повторить" : "Показать ещё") {
                        Task { await vm.loadMore() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(vm.loadingMore)
                    .frame(maxWidth: .infinity)
                    .onAppear { if !vm.moreFailed { Task { await vm.loadMore() } } }
                }

                if !session.isLoggedIn {
                    // Брони живут в аккаунте (сервер: ['auth']) — без входа
                    // показывать нечего, и пустой список тут врал бы.
                    VStack(alignment: .leading, spacing: YMSpace.sm) {
                        Text("Войдите в аккаунт")
                            .font(YMFont.headline).foregroundStyle(YMColor.text)
                        Text("Брони жилья хранятся в вашем профиле.")
                            .font(YMFont.callout).foregroundStyle(YMColor.muted)
                        Button("Войти") { go(.auth) }
                            .buttonStyle(YMPrimaryButtonStyle())
                            .padding(.top, YMSpace.sm)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, YMSpace.md)
                } else if vm.loading && vm.trips.isEmpty {
                    ForEach(0..<2, id: \.self) { _ in
                        SkeletonBox(radius: YMRadius.card).frame(height: 150)
                    }
                } else if !vm.loading && vm.trips.isEmpty, let e = vm.loadError {
                    Text(e + ". Потяните вниз, чтобы обновить.")
                        .font(YMFont.callout)
                        .foregroundStyle(YMColor.statusCancel)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, YMSpace.md)
                } else if !vm.loading && vm.trips.isEmpty {
                    // Экран и так внутри «Жилья» (открыт из поиска): совет идти
                    // «на главную» уводил из раздела.
                    Text("Поездок пока нет. Найдите жильё в поиске — после брони поездка появится здесь.")
                        .font(YMFont.callout)
                        .foregroundStyle(YMColor.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, YMSpace.md)
                }

                Color.clear.frame(height: YMSpace.xxl)
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.md)
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Мои поездки")
        .navigationBarTitleDisplayMode(.inline)
        .task { if session.isLoggedIn { await vm.load(full: false) } }
        .onChange(of: session.isLoggedIn) { logged in
            if logged { Task { await vm.load() } }
            // Сессия кончилась (или выход) на открытом экране: брони прежнего
            // аккаунта оставались видны под надписью «Войдите в аккаунт».
            else { vm.trips = []; vm.loadError = nil }
        }
        .refreshable { if session.isLoggedIn { await vm.load() } }
        // Круг Г: вернулись из фона — хозяин мог подтвердить/отменить; тихо перечитываем первую страницу.
        .onChange(of: scenePhase) { phase in
            if phase == .active, session.isLoggedIn { Task { await vm.load(full: false) } }
        }
        .confirmationDialog(
            "Отменить бронь?",
            isPresented: Binding(get: { toCancel != nil }, set: { if !$0 { toCancel = nil } }),
            titleVisibility: .visible
        ) {
            Button("Отменить бронь", role: .destructive) {
                if let t = toCancel {
                    toCancel = nil
                    Task { await vm.cancel(t) }
                }
            }
            Button("Оставить", role: .cancel) { toCancel = nil }
        } message: {
            Text(cancelWarning)
        }
        .alert(vm.message ?? "", isPresented: Binding(
            get: { vm.message != nil }, set: { if !$0 { vm.message = nil } }
        )) {
            Button("Понятно") { vm.message = nil }
        }
        .navigationDestination(isPresented: Binding(
            get: { route != nil }, set: { if !$0 { route = nil } }
        )) {
            switch route {
            case .unit(let s): LodgingUnitView(slug: s)
            case .auth:        AuthView()
            case .none:        EmptyView()
            }
        }
    }

    /// Предупреждение про срок бесплатной отмены — текст собирает LodgingText,
    /// он же проверяется тестами на реальных бронях.
    private var cancelWarning: String {
        guard let t = toCancel else { return "" }
        return LodgingText.cancelWarning(t)
    }
}

private struct LodgingTripCard: View {
    let trip: LodgingTrip
    let onOpen: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            info
                .contentShape(Rectangle())
                .onTapGesture(perform: onOpen)

            HStack {
                Text(Money.format(trip.totalValue))
                    .font(YMFont.headline).foregroundStyle(YMColor.text)
                Spacer()
                if trip.cancellable {
                    Button("Отменить") {
                        Haptics.warning()
                        onCancel()
                    }
                    .font(YMFont.subhead)
                    .foregroundStyle(YMColor.statusCancel)
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, YMSpace.sm)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.md)
        .ymCard()
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(trip.unit?.title ?? "Объект")
                        .font(YMFont.headline).foregroundStyle(YMColor.text)
                        .multilineTextAlignment(.leading)
                    Text(LodgingText.join([trip.unit?.subtypeLabel, trip.shop?.name]))
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
                Spacer(minLength: YMSpace.sm)
                StatusPill(text: trip.statusText, kind: pillKind, solid: false)
            }

            Text(LodgingText.tripDates(trip))
                .font(YMFont.body).foregroundStyle(YMColor.text)
                .padding(.top, YMSpace.sm)

            Text(LodgingText.tripStay(trip))
                .font(YMFont.caption).foregroundStyle(YMColor.muted)

            // А116: невозвратный тариф — у подтверждённой брони (true/nil — как раньше, без строки).
            if trip.freeCancel == false && trip.status == "confirmed" {
                Text(LodgingText.nonRefundable)
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
            }

            if let ph = trip.shop?.phone, !ph.isEmpty {
                // Номер был простым текстом: ни позвонить, ни скопировать —
                // перед заездом гость перепечатывал его вручную.
                let digits = ph.filter { $0.isNumber || $0 == "+" }
                if !digits.isEmpty, let url = URL(string: "tel:" + digits) {
                    Link(destination: url) {
                        Text("Телефон объекта: " + ph)
                            .font(YMFont.caption).foregroundStyle(YMColor.accent)
                    }
                } else {
                    Text("Телефон объекта: " + ph)
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Цвет бейджа по коду состояния брони (подпись даёт сервер).
    /// Сам разбор кодов — в LodgingText.tone, он под тестами.
    private var pillKind: StatusPill.Kind {
        switch LodgingText.tone(trip.status) {
        case .cancel:  return .cancel
        case .done:    return .done
        case .active:  return .enRoute
        case .pending: return .pending
        }
    }
}
