//
//  ProfileView.swift — Профиль (premium-клиент)
//
//  Макет ProfilePhone: аватар 72 (золотой градиент), имя, телефон, 📍 город;
//  быстрые статы (заказы/избранное/записи; записи считаются по GET api/v1/appointments);
//  переключатель темы (Система/Светлая/Тёмная);
//  меню: Адреса, Уведомления (бейдж), Оплата, Мои записи, Поддержка, Выйти (красный),
//  удаление аккаунта. Токены, light+dark, Dynamic Type, Reduce Motion.
//
//  ИНИЦИАЛИЗАТОР (для навигации из RootTabView):
//    ProfileView(onOpenAddresses: (() -> Void)? = nil,
//                onOpenBookings:  (() -> Void)? = nil,
//                onOpenNotifications: (() -> Void)? = nil,
//                onOpenPayment:   (() -> Void)? = nil,
//                onOpenSupport:   (() -> Void)? = nil)
//  Если колбэк не передан — экран сам открывает соответствующий раздел через
//  внутренний NavigationStack (AddressesView / BookingsView).
//
//  ТЕМА: пишет в @AppStorage(AppStorageKey.theme) == "appearance" — ТОТ ЖЕ ключ,
//  который читает YumurtaApp.colorScheme (значения "system"|"light"|"dark").
//
//  ПРИВЯЗКА К API (как в старом ProfileView):
//    • GET  api/v1/profile                → Profile
//    • GET  api/v1/orders                 → [Order]   (счётчик «заказы»)
//    • GET  api/v1/favorites + product-favorites (счётчик «в избранном»)
//    • POST api/v1/auth/logout            (выход) → Session.signOut()
//    • DELETE api/v1/profile              (удаление аккаунта) → см. TODO(API) ниже
//

import SwiftUI

struct ProfileView: View {
    @EnvironmentObject private var session: Session

    // Внешняя навигация (опционально). nil → внутренний NavigationStack push.
    private let onOpenAddresses: (() -> Void)?
    private let onOpenBookings: (() -> Void)?
    private let onOpenNotifications: (() -> Void)?
    private let onOpenPayment: (() -> Void)?
    private let onOpenSupport: (() -> Void)?

    init(onOpenAddresses: (() -> Void)? = nil,
         onOpenBookings: (() -> Void)? = nil,
         onOpenNotifications: (() -> Void)? = nil,
         onOpenPayment: (() -> Void)? = nil,
         onOpenSupport: (() -> Void)? = nil) {
        self.onOpenAddresses = onOpenAddresses
        self.onOpenBookings = onOpenBookings
        self.onOpenNotifications = onOpenNotifications
        self.onOpenPayment = onOpenPayment
        self.onOpenSupport = onOpenSupport
    }

    @AppStorage(AppStorageKey.theme) private var theme = "light"
    @AppStorage(YMFlags.newOrderLookKey) private var newOrderLook = true
    /// Тема экрана из выбранного оформления (реактивно через @AppStorage).
    private var themeScheme: ColorScheme? {
        switch theme { case "light": return .light; case "dark": return .dark; default: return nil }
    }

    @State private var profile: Profile?
    @State private var ordersCount = 0
    @State private var favCount = 0
    @State private var bookingsCount = 0
    @State private var unreadNotifs = 0
    /// Последние заказы для миниатюр в строке «Мои заказы» (из уже загружаемого списка, без нового запроса).
    @State private var recentOrders: [Order] = []
    /// «Отправить посылку» (А79): кнопка — только если quote отвечает 200;
    /// «Мои посылки» — ещё и когда посылки уже были (раздел могли выключить).
    @State private var parcelCanSend = false
    @State private var hasParcels = false
    /// А97: GET /api/v1/features — «Отправить посылку» и «Стать курьером».
    @ObservedObject private var features = FeaturesStore.shared
    @ObservedObject private var adChatFeature = AdChatFeature.shared
    @ObservedObject private var shopChatFeature = ShopChatFeature.shared
    /// А97: у аккаунта уже есть заявка курьера (GET /pool/me) — пункт виден и при courier_signup: false.
    @State private var courierHasRecord = false
    /// Гость нажал «Стать курьером» / «Отправить посылку» — после входа открываем этот экран.
    @State private var afterAuth: AfterAuthTarget?
    private enum AfterAuthTarget { case courier, parcel }
    /// А102: гость тапнул push ответа поддержки или посылки — экран откроем после входа.
    /// Отдельно от ProfilePushIntent: его 15 с не хватает на вход по коду. Профиль закрыли
    /// или ушли со входа, не войдя, — забываем.
    @State private var pendingPush: ProfilePushIntent.Screen?

    /// «Отправить посылку»: parcels: true / false — сервер сказал прямо; неизвестно (старый сервер,
    /// нет сети) — как раньше, по quote.
    private var parcelSendShown: Bool { features.current.parcels ?? parcelCanSend }
    /// «Стать курьером»: courier_signup: true — всем; заявка уже есть — вошедшему всегда.
    private var courierShown: Bool { features.current.courierSignup == true || (session.isLoggedIn && courierHasRecord) }

    // Внутренняя навигация по разделам профиля (стек маршрутов).
    @State private var path = NavigationPath()

    @State private var showLogoutConfirm = false
    @State private var showDeleteConfirm = false
    @State private var deleteError: String?
    /// Остаток на кошельке перед удалением (А719): предупреждение в окне подтверждения.
    /// Баланс читаем до показа окна; ошибка/таймаут чтения удаление не блокирует.
    @State private var deleteWalletNote: String?
    @State private var checkingWallet = false
    /// Сообщение после удаления (wallet_left): профиль уже показывает «Вы не вошли».
    @State private var deleteDoneNote: String?
    /// Удаление аккаунта в полёте: повторное «Удалить» слало второй DELETE
    /// (уже без сессии — 401), а итог первого терялся.
    @State private var deleting = false
    /// Профиль не загрузился (нет сети) — раньше шапка молча показывала
    /// «Профиль» и нули, без причины и без повтора.
    @State private var profileFailed = false

    private var displayName: String { profile?.name?.isEmpty == false ? profile!.name! : "Профиль" }
    private var avatarLetter: String { String((profile?.name ?? "U").prefix(1)).uppercased() }

    /// Содержимое стека навигации профиля (корень листа).
    private var rootScreen: some View {
        ScrollView {
            VStack(spacing: 0) {
                if session.isLoggedIn {
                    AnyView(header)
                    // Светлый лист со скруглением сверху 38; пункты — белыми карточками.
                    VStack(spacing: YMForm.cardGap) {
                        if profileFailed && profile == nil {
                            HStack(spacing: YMSpace.sm) {
                                Text("Не удалось загрузить профиль. Проверьте связь.")
                                    .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                                Spacer(minLength: 0)
                                Button("Повторить") { Task { await load() } }
                                    .font(YMFont.caption)
                            }
                            .padding(.top, YMSpace.xs)
                        }
                        if let note = emailNote { emailNoteRow(note) }
                        AnyView(ordersCard)
                        // Карта клиента: тап открывает лист «Код для бонусов». Блок сам
                        // ничего не рисует, если код не пришёл.
                        if let code = profile?.clientCode {
                            ClientCardBlock(code: code, balance: profile?.bonusBalance)
                            LoyaltySpendDefaultToggle()
                        }
                        AnyView(menu)
                        AnyView(themeSwitcher)
                        AnyView(deleteAccountButton)
                    }
                    .padding(.horizontal, YMForm.screenPadding)
                    .padding(.top, 22)
                    .padding(.bottom, YMSpace.xxxl)
                    .frame(maxWidth: .infinity)
                    .background(YMUi.screenBg, in: RoundedCorner(tl: YMForm.sheetRadius, tr: YMForm.sheetRadius))
                } else {
                    AnyView(loggedOut)
                    // Паритет с Android: гостю доступны разделы, которым вход не
                    // нужен (оформление, подарочная карта, вакансии, избранное,
                    // настройки, поддержка). Раньше профиль гостя был тупиком.
                    VStack(spacing: YMForm.cardGap) {
                        AnyView(themeSwitcher)
                        AnyView(guestMenu)
                    }
                    .padding(.horizontal, YMForm.screenPadding)
                    .padding(.top, 22)
                    .padding(.bottom, YMSpace.xxxl)
                    .frame(maxWidth: .infinity)
                    .background(YMUi.screenBg, in: RoundedCorner(tl: YMForm.sheetRadius, tr: YMForm.sheetRadius))
                }
            }
            .ymReadableWidth()
        }
        // Чёрная шапка уходит под строку навигации; ниже — светлый фон.
        .background(
            ZStack(alignment: .top) {
                YMUi.screenBg
                YMUi.header.frame(height: 340)
            }
            .ignoresSafeArea()
        )
        .navigationTitle("Профиль")
        .navigationBarTitleDisplayMode(.inline)
        // Заголовок строки навигации скрыт: имя уже в шапке (на чёрном он был бы нечитаем).
        .toolbar { ToolbarItem(placement: .principal) { Text("").accessibilityHidden(true) } }
        .navigationDestination(for: ProfileRoute.self) { route in
            profileDestination(route)
        }
        .navigationDestination(for: ParcelRoute.self) { route in
            ParcelRouteView(route: route,
                            open: { path.append($0) },
                            replace: { next in
                                if !path.isEmpty { path.removeLast() }
                                path.append(next)
                            })
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            // Падение при открытии профиля (iPhone): тип всего экрана со всеми строками и
            // модификаторами строился одним значением на стеке главного потока и переполнял
            // его. AnyView обрывает это накопление; вид и поведение те же.
            AnyView(rootScreen)
        }
        // Профиль открывается модально (sheet) и НЕ наследует preferredColorScheme
        // корневого экрана — применяем тему здесь же, чтобы смена «Светлая/Тёмная»
        // менялась на экране профиля сразу, без переоткрытия.
        .preferredColorScheme(themeScheme)
        .task { if session.isLoggedIn { await load() } }
        .task { await features.refresh() }
        // Push/строка ленты «кошелёк пополнен», «ответ поддержки»: раньше
        // открывался только корень профиля — нужный раздел искали сами.
        .onAppear { consumePushIntent() }
        // Круг И: значок «Сообщения по объявлениям» (GET ad-threads/unread); 404/503 — пункт скрывается.
        .task(id: session.isLoggedIn) { await adChatFeature.refreshUnread() }
        // Круг Н: значок «Сообщения заведениям» (GET shop-threads/unread); 404/503 — пункт скрывается.
        .task(id: session.isLoggedIn) { await shopChatFeature.refreshUnread() }
        // А102: профиль закрыли, не войдя, — отложенный переход из push забываем.
        .onDisappear { if !session.isLoggedIn { pendingPush = nil } }
        .onReceive(NotificationCenter.default.publisher(for: ProfilePushIntent.note)) { _ in consumePushIntent() }
        // Push посылки или новый вызов — видимость раздела перепроверяем.
        .onReceive(NotificationCenter.default.publisher(for: .ymParcelPushed)) { _ in
            guard session.isLoggedIn else { return }
            ParcelGate.invalidate()
            Task { await loadParcelGate() }
        }
        // А97: решение по заявке курьера — видимость пункта перепроверяем.
        .onReceive(NotificationCenter.default.publisher(for: .ymCourierPushed)) { _ in
            guard session.isLoggedIn else { return }
            CourierGate.invalidate()
            Task { courierHasRecord = await CourierGate.check() }
        }
        .onChange(of: session.isLoggedIn) { logged in
            if logged {
                Task { await load() }
                // Гость нажимал «Стать курьером» / «Отправить посылку» — вошёл: открываем экран
                // (после того как экран входа закроется).
                // А102: гость тапнул push (переписка, посылка) и вошёл — открываем его экран.
                if let push = pendingPush {
                    pendingPush = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        guard session.isLoggedIn else { return }
                        path = NavigationPath()
                        openPush(push)
                    }
                }
                if let next = afterAuth {
                    afterAuth = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        guard session.isLoggedIn else { return }
                        path = NavigationPath()
                        switch next {
                        case .courier: path.append(ProfileRoute.courier)
                        case .parcel:  path.append(ParcelRoute.send(nil))
                        }
                    }
                }
            } else {
                profile = nil; BonusCardCache.code = nil; BonusCardCache.balance = nil
                // Счётчики прежнего аккаунта не должны показываться следующему,
                // пока у него грузится профиль.
                ordersCount = 0; favCount = 0; bookingsCount = 0; unreadNotifs = 0; recentOrders = []
                parcelCanSend = false; hasParcels = false
                ParcelGate.reset()
                courierHasRecord = false
                CourierGate.reset()
                // Сессия кончилась на открытом разделе (кошелёк, бонусы, записи):
                // экран прежнего аккаунта оставался в стеке, и после входа другого
                // человека тот видел чужие данные. Возвращаемся к корню профиля.
                if !path.isEmpty { path = NavigationPath() }
            }
        }
        // Вернулись к корню профиля (например, из уведомлений) — счётчик обновляем.
        // Только счётчик уведомлений: полная перезагрузка дублировала запросы
        // и при сбое сети стирала шапку профиля.
        // Шапку перечитываем тоже (после «Редактировать профиль» там было старое
        // имя и телефон), но без стирания: не пришло — остаётся прежняя.
        .onChange(of: path.count) { n in
            // Гость ушёл со входа, не войдя, — отложенный переход забываем.
            if n == 0, !session.isLoggedIn { afterAuth = nil; pendingPush = nil }
            if n == 0, session.isLoggedIn {
                Task {
                    await loadUnread()
                    if let p: Profile = try? await API.shared.get("api/v1/profile"), session.isLoggedIn { profile = p; BonusCardCache.code = p.clientCode; BonusCardCache.balance = p.bonusBalance }
                    await loadParcelGate()
                    // А97: заявку курьера могли только что отправить (кэш — без лишнего запроса).
                    let courier = await CourierGate.check()
                    if session.isLoggedIn { courierHasRecord = courier }
                }
            }
        }
        .confirmationDialog("Выйти из аккаунта?", isPresented: $showLogoutConfirm, titleVisibility: .visible) {
            Button("Выйти", role: .destructive) { logout() }
            Button("Отмена", role: .cancel) {}
        }
        .confirmationDialog("Удалить аккаунт? Это действие необратимо.",
                            isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Удалить аккаунт", role: .destructive) { deleteAccount() }
            Button("Отмена", role: .cancel) {}
        } message: {
            if let n = deleteWalletNote { Text(n) }
        }
        .alert("Аккаунт не удалён", isPresented: Binding(
            get: { deleteError != nil }, set: { if !$0 { deleteError = nil } }
        )) {
            Button("Понятно", role: .cancel) { deleteError = nil }
        } message: {
            Text(deleteError ?? "")
        }
        // Остаток после удаления — окном, а не тостом: фраза длинная, тост гаснет за 2,5 с.
        .alert("Аккаунт удалён", isPresented: Binding(
            get: { deleteDoneNote != nil }, set: { if !$0 { deleteDoneNote = nil } }
        )) {
            // Аккаунт закрыт — «Мои обращения» недоступны; за остатком пишут на почту поддержки.
            Button("Написать") { deleteDoneNote = nil; writeSupportAfterDelete() }
            Button("Понятно", role: .cancel) { deleteDoneNote = nil }
        } message: {
            Text(deleteDoneNote ?? "")
        }
    }

    // ── Экраны разделов профиля (единый билдер для NavigationPath) ──
    @ViewBuilder
    private func profileDestination(_ route: ProfileRoute) -> some View {
        switch route {
        case .addresses:    AddressesView()
        case .bookings:     BookingsView()
        case .notifications: NotificationsView()
        case .editProfile:  EditProfileView()
        case .settings:     SettingsView()
        case .support:      SupportView()
        case .plus:         PlusView()
        case .loyalty:      LoyaltyView()
        case .wallet:       WalletView()
        // FavoritesScreen(…) без аргументов: у типа их нет вовсе
        // (DiscoverView.swift), переходы он делает сам.
        case .favorites:    FavoritesScreen()
        case .about:        AboutView()
        case .myAds:        MyAdsView()
        case .bonuses:      BonusesView()
        case .referral:     ReferralView()
        case .gift:         GiftCardView()
        case .jobs:         JobsView()
        case .applications: ApplicationsView()
        case .returns:      ReturnsView()
        case .shoppingLists: ShoppingListsView(onOpen: { path.append(ProfileRoute.shoppingList($0)) },
                                               onLogin: { path.append(ProfileRoute.auth) })
        case .shoppingList(let id): ShoppingListView(id: id, onDeleted: { if !path.isEmpty { path.removeLast() } })
        case .auth:         AuthView()
        // А97: «Стать курьером»; 422 errors.phone — «Редактировать профиль» поверх.
        case .courier:      CourierSignupView(openEditProfile: { path.append(ProfileRoute.editProfile) })
        // А102: переписка с поддержкой (push type=support + ticket_id, строка ленты).
        case .supportTicket(let id): SupportTicketView(id: id)
        case .myReservations: MyReservationsView()
        // П-84: «Покупки» и карточка покупки.
        case .purchases:    PurchasesView(onOpen: { path.append(ProfileRoute.purchase($0)) },
                                          onLogin: { path.append(ProfileRoute.auth) })
        case .purchase(let id): PurchaseDetailView(id: id)
        // А5453/А5454: лента города, мои посты, пост (push city_feed), поиск в городе, мои брони.
        case .cityFeed:     CityFeedView()
        case .cityMyPosts:  CityFeedView(mineOnly: true)
        case .cityPost(let id): CityPostScreen(postId: id)
        case .cityFind:     CityFindView()
        case .cityReservations: CityMyReservationsView()
        // А5456: «Подарки» и экран подарка.
        case .gifts:        GiftsListView(onOpen: { path.append(ProfileRoute.giftDetail($0)) },
                                          onLogin: { path.append(ProfileRoute.auth) })
        case .giftDetail(let id): GiftDetailView(giftId: id)
        // А5459: «Чат города» и комната (push chat_reply).
        case .chatRooms:    ChatRoomsView()
        case .chatRoom(let rid, let cid, let mid): ChatRoomView(roomId: rid, cityId: cid > 0 ? cid : nil, focusMessageId: mid)
        case .myReviews:    MyReviewsView()
        case .myData:       MyDataView()
        case .adThreads:    AdThreadsListView()
        case .adThread(let id): AdChatRoomView(threadId: id, initial: nil)
        case .shopThreads:  ShopThreadsListView()
        case .shopThread(let id): ShopChatRoomView(threadId: id, initial: nil)
        case .giveaways:    GiveawaysView()
        case .productAlerts: ProductAlertsView()
        case .challenges:   ChallengesView()
        }
    }

    // ── Шапка (редизайн, ТЗ 5.11): чёрная, аватар, бонусы плашкой, имя, телефон, карандаш ──
    private var header: some View {
        HStack(alignment: .center, spacing: YMSpace.lg) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [YMPalette.gold, YMPalette.goldDeep],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 68, height: 68)
                Text(avatarLetter)
                    .ymFont(26, weight: .heavy)
                    .foregroundStyle(YMPalette.goldInk)
                // Паритет с Android: фото профиля (поле avatar, путь от корня сайта).
                // Не загрузилось или его нет — остаётся буква на золотом круге.
                if let url = API.imageURL(profile?.avatar) {
                    CachedAsyncImage(url: url, maxPixel: 220) { phase in
                        if let img = phase.image {
                            img.resizable().scaledToFill()
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: 68, height: 68)
                    .clipShape(Circle())
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                if let b = profile?.bonusBalance {
                    HStack(spacing: 4) {
                        Image(systemName: "star.circle.fill").ymIcon(12, weight: .semibold)
                        Text("Бонусов: \(Money.formatPlain(b))").ymText(YMText.badge)
                    }
                    .foregroundStyle(YMPalette.goldInk)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(YMUi.accentFill, in: Capsule())
                }
                Text(displayName)
                    .ymText(YMText.sectionTitle)
                    .foregroundStyle(YMUi.onHeader).lineLimit(1)
                if let phone = profile?.phone, !phone.isEmpty {
                    Text(AdPhoneFmt.pretty(phone)).ymText(YMText.description).foregroundStyle(YMUi.onHeader.opacity(0.7))
                }
                if let city = session.cityName, !city.isEmpty {
                    Text("📍 \(city)").ymText(YMText.caption).foregroundStyle(YMUi.onHeader.opacity(0.7))
                }
            }
            Spacer(minLength: 0)
            // Карандаш — то же действие, что строка «Редактировать профиль».
            Button { Haptics.light(); path.append(ProfileRoute.editProfile) } label: {
                Image(systemName: "pencil")
                    .ymIcon(15, weight: .semibold)
                    .foregroundStyle(YMUi.onHeader)
                    .frame(width: YMForm.closeButton, height: YMForm.closeButton)
                    .background(YMUi.onHeader.opacity(0.14), in: Circle())
                    .contentShape(Circle().inset(by: -4))   // зона нажатия 44 pt
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Редактировать профиль")
        }
        .padding(.horizontal, YMForm.screenPadding)
        .padding(.top, YMSpace.md)
        .padding(.bottom, 30)
    }

    // ── А114: почта не подтверждена / письма не доходят ──
    /// Текст строки под шапкой; nil — с почтой всё в порядке (или старый сервер).
    private var emailNote: (text: String, problem: Bool)? {
        guard let p = profile, !(p.email ?? "").trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        if p.emailProblem != nil { return ("Письма на эту почту не доходят — укажите другую", true) }
        if p.emailVerified == false { return ("Почта не подтверждена — подтвердить", false) }
        return nil
    }

    private func emailNoteRow(_ note: (text: String, problem: Bool)) -> some View {
        Button {
            Haptics.light()
            path.append(ProfileRoute.editProfile)
        } label: {
            HStack(spacing: YMSpace.sm) {
                Image(systemName: note.problem ? "exclamationmark.triangle.fill" : "envelope.badge")
                    .foregroundStyle(note.problem ? YMColor.statusCancel : YMColor.accent)
                Text(note.text)
                    .font(YMFont.caption)
                    .foregroundStyle(note.problem ? YMColor.statusCancel : YMColor.text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .ymIcon(12, weight: .semibold)
                    .foregroundStyle(YMColor.muted)
            }
            .padding(.horizontal, YMSpace.lg).padding(.vertical, YMSpace.md)
            .background(YMUi.card, in: RoundedRectangle(cornerRadius: YMForm.cardRadius, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // ── Переключатель темы (пишет в реальный @AppStorage-ключ root) ──
    private var themeSwitcher: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Оформление")
                .ymText(YMText.sectionTitle)
                .foregroundStyle(YMUi.text)
            YMSegmentedControl(options: ThemeOption.allCases.map { $0.title },
                               index: Binding(
                                   get: { ThemeOption(storage: theme).index },
                                   set: { theme = ThemeOption(index: $0).storage }
                               ))
            Toggle("Новый вид корзины и оформления", isOn: $newOrderLook)
                .ymText(YMText.body)
                .tint(YMColor.accent)
        }
        .padding(YMForm.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(YMUi.card, in: RoundedRectangle(cornerRadius: YMForm.cardRadius, style: .continuous))
    }

    // ── «Мои заказы»: строка + миниатюры последних заказов (логотипы заведений из уже загруженного списка) ──
    private var ordersCard: some View {
        card {
            menuRow(icon: "bag", label: "Мои заказы", detail: ordersCount > 0 ? "\(ordersCount)" : nil) {
                NavCoordinator.shared.revealForPush(closeAll: true) { DeepLinkRouter.shared.requestedTab = 3 }
            }
            if !recentOrders.isEmpty {
                HStack(spacing: 8) {
                    ForEach(recentOrders) { o in
                        LogoBadge(url: API.thumbURL(o.shopLogoThumb, o.shopLogo),
                                  letter: (o.shopName ?? "?").prefix(1).uppercased(), size: 44)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16).padding(.bottom, 14)
                .accessibilityHidden(true)
            }
        }
    }

    // ── Программы и бонусы ──
    private var loyaltyMenu: some View {
        card {
            // Yumurta Plus и «Уровень лояльности» временно скрыты по требованию.
            menuRow(icon: "wallet.pass", label: "Кошелёк") { path.append(ProfileRoute.wallet) }
            divider
            menuRow(icon: "megaphone", label: "Мои объявления") { path.append(ProfileRoute.myAds) }
            divider
            if adChatFeature.available {
                menuRow(icon: "bubble.left.and.bubble.right", label: "Сообщения по объявлениям",
                        badge: adChatFeature.unread > 0 ? String(min(adChatFeature.unread, 99)) : nil) {
                    path.append(ProfileRoute.adThreads)
                }
                divider
            }
            if shopChatFeature.available {
                menuRow(icon: "text.bubble", label: "Сообщения заведениям",
                        badge: shopChatFeature.unread > 0 ? String(min(shopChatFeature.unread, 99)) : nil) {
                    path.append(ProfileRoute.shopThreads)
                }
                divider
            }
            menuRow(icon: "trophy", label: "Розыгрыши") { path.append(ProfileRoute.giveaways) }
            divider
            menuRow(icon: "star.circle", label: "Бонусы") { path.append(ProfileRoute.bonuses) }
            divider
            // Волна 2: челленджи «N заказов за M дней».
            menuRow(icon: "target", label: "Задания") { path.append(ProfileRoute.challenges) }
            divider
            menuRow(icon: "gift", label: "Подарочная карта") { path.append(ProfileRoute.gift) }
            divider
            menuRow(icon: "person.2", label: "Пригласить друга") { path.append(ProfileRoute.referral) }
            divider
            menuRow(icon: "arrow.uturn.backward", label: "Возвраты") { path.append(ProfileRoute.returns) }
            divider
            menuRow(icon: "star.bubble", label: "Мои отзывы") { path.append(ProfileRoute.myReviews) }
            divider
            menuRow(icon: "briefcase", label: "Вакансии") { path.append(ProfileRoute.jobs) }
            divider
            menuRow(icon: "doc.text", label: "Мои отклики") { path.append(ProfileRoute.applications) }
        }
    }

    // ── Меню ──
    private var menu: some View {
        VStack(spacing: YMForm.cardGap) {
            card {
                menuRow(icon: "mappin.and.ellipse", label: "Адреса доставки", action: { openAddresses() }, trailing: {
                    Button { Haptics.light(); openAddresses() } label: {
                        Text("Добавить").ymText(YMText.badge)
                            .foregroundStyle(YMUi.text)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(YMUi.segmentBg, in: Capsule())
                    }
                    .buttonStyle(.plain)
                })
                divider
                menuRow(icon: "bell", label: "Уведомления", badge: unreadNotifs > 0 ? "\(unreadNotifs)" : nil) {
                    path.append(ProfileRoute.notifications)
                }
                divider
                menuRow(icon: "calendar", label: "Мои записи", detail: bookingsCount > 0 ? "\(bookingsCount)" : nil) { openBookings() }
                divider
                menuRow(icon: "cart", label: "Покупки") { path.append(ProfileRoute.purchases) }
                divider
                menuRow(icon: "fork.knife", label: "Мои брони столиков") { path.append(ProfileRoute.myReservations) }
                divider
                menuRow(icon: "list.bullet.rectangle", label: "Мои списки покупок") { path.append(ProfileRoute.shoppingLists) }
                divider
                // «Избранное» переехало сюда из нижней вкладки: её место занял
                // раздел объявлений.
                menuRow(icon: "heart", label: "Избранное", detail: favCount > 0 ? "\(favCount)" : nil) { path.append(ProfileRoute.favorites) }
                divider
                // Волна 2: «Сообщить о снижении цены / о поступлении» — список подписок.
                menuRow(icon: "bell.badge", label: "Подписки на товары") { path.append(ProfileRoute.productAlerts) }
            }
            loyaltyMenu
            if parcelSendShown || parcelCanSend || hasParcels || courierShown { parcelMenu }
            // А5453/А5454: «Мой город», «Мои посты», «Мои брони» — только при включённых разделах.
            if features.current.cityFeed || features.current.cityFind { cityMenu }
            if features.current.gifts { giftsMenu }
            if features.current.cityChat { chatMenu }
            card {
                menuRow(icon: "questionmark.circle", label: "Частые вопросы") { path.append(ProfileRoute.support) }
                divider
                menuRow(icon: "doc.plaintext", label: "Правовые документы") { path.append(ProfileRoute.settings) }
                divider
                // П-95: 152-ФЗ — копия данных, исправление, удаление, отзыв согласия.
                menuRow(icon: "lock.shield", label: "Мои данные") { path.append(ProfileRoute.myData) }
                divider
                menuRow(icon: "pencil", label: "Редактировать профиль") { path.append(ProfileRoute.editProfile) }
                divider
                menuRow(icon: "gearshape", label: "Настройки") { path.append(ProfileRoute.settings) }
                divider
                menuRow(icon: "lifepreserver", label: "Поддержка") { path.append(ProfileRoute.support) }
                divider
                menuRow(icon: "info.circle", label: "О Yumurta") { path.append(ProfileRoute.about) }
                divider
                menuRow(icon: "rectangle.portrait.and.arrow.right", label: "Выйти", danger: true, chevron: false) { showLogoutConfirm = true }
            }
        }
    }

    // ── «Мой город» (А5453) и «Найти в городе» (А5454) ──
    private var cityMenu: some View {
        card {
            if features.current.cityFeed {
                menuRow(icon: "building.2", label: "Мой город") { path.append(ProfileRoute.cityFeed) }
                divider
                menuRow(icon: "text.bubble", label: "Мои посты") { openCityMyPosts() }
            }
            if features.current.cityFind {
                if features.current.cityFeed { divider }
                menuRow(icon: "mappin.and.ellipse", label: "Найти товар в городе") { path.append(ProfileRoute.cityFind) }
                divider
                menuRow(icon: "bag", label: "Мои брони товаров") { path.append(ProfileRoute.cityReservations) }
            }
        }
    }

    // ── «Подарки» (А5456): только при features.gifts ──
    private var giftsMenu: some View {
        card {
            menuRow(icon: "gift", label: "Подарки") { path.append(ProfileRoute.gifts) }
        }
    }

    // ── «Чат города» (А5459): только при features.city_chat ──
    private var chatMenu: some View {
        card {
            menuRow(icon: "bubble.left.and.bubble.right", label: "Чат города") { path.append(ProfileRoute.chatRooms) }
        }
    }

    /// «Мои посты» — только вошедшему: гостю сначала вход.
    private func openCityMyPosts() {
        if session.isLoggedIn { path.append(ProfileRoute.cityMyPosts) } else { path.append(ProfileRoute.auth) }
    }

    // ── Посылки (А79): видно, только если раздел включён или посылки уже были ──
    // А97: здесь же «Стать курьером»; «Отправить посылку» — по features.parcels (неизвестно — как раньше).
    private var parcelMenu: some View {
        card {
            if parcelSendShown {
                menuRow(icon: "shippingbox", label: "Отправить посылку") { path.append(ParcelRoute.send(nil)) }
            }
            if parcelCanSend || hasParcels || parcelSendShown {
                if parcelSendShown { divider }
                menuRow(icon: "truck.box", label: "Мои посылки") { path.append(ParcelRoute.list(canSend: parcelSendShown)) }
            }
            if courierShown {
                if parcelSendShown || parcelCanSend || hasParcels { divider }
                menuRow(icon: "bicycle", label: "Стать курьером") { path.append(ProfileRoute.courier) }
            }
        }
    }

    /// Белая карточка со строками.
    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .frame(maxWidth: .infinity)
            .background(YMUi.card, in: RoundedRectangle(cornerRadius: YMForm.cardRadius, style: .continuous))
    }

    private var divider: some View {
        Rectangle().fill(YMColor.hairline).frame(height: 1).padding(.leading, 62)
    }

    private func menuRow(icon: String, label: String, badge: String? = nil, detail: String? = nil,
                         danger: Bool = false, chevron: Bool = true,
                         action: @escaping () -> Void) -> AnyView {
        menuRow(icon: icon, label: label, badge: badge, detail: detail, danger: danger, chevron: chevron,
                action: action, trailing: { EmptyView() })
    }

    private func menuRow<Trailing: View>(icon: String, label: String, badge: String? = nil, detail: String? = nil,
                                         danger: Bool = false, chevron: Bool = true,
                                         action: @escaping () -> Void,
                                         @ViewBuilder trailing: () -> Trailing) -> AnyView {
        // AnyView: см. AnyView(rootScreen) в body — строк 22, без стирания тип экрана раздувал стек.
        AnyView(HStack(spacing: 0) {
            Button(action: { Haptics.light(); action() }) {
                HStack(spacing: YMSpace.md) {
                    Image(systemName: icon)
                        .ymIcon(17, weight: .regular)
                        .foregroundStyle(danger ? YMColor.statusCancel : YMUi.text)
                        .frame(width: 30, height: 30)
                    Text(label)
                        .ymText(YMText.body)
                        .foregroundStyle(danger ? YMColor.statusCancel : YMUi.text)
                    Spacer(minLength: 8)
                    if let detail {
                        Text(detail).ymText(YMText.description).foregroundStyle(YMUi.textSecondary)
                    }
                    if let badge {
                        Text(badge)
                            .ymText(YMText.badge)
                            .foregroundStyle(YMPalette.goldInk)
                            .frame(minWidth: 20, minHeight: 20)
                            .padding(.horizontal, 6)
                            .background(YMColor.accent, in: Capsule())
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            trailing()
            if chevron {
                Image(systemName: "chevron.right")
                    .ymIcon(13, weight: .semibold)
                    .foregroundStyle(YMUi.textSecondary)
                    .padding(.leading, 8)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 13))
    }

    // ── Меню гостя: разделы без входа (как в Android) ──
    private var guestMenu: some View {
        card {
            // А97: «Отправить посылку» и «Стать курьером» — когда сервер их включил; сначала вход.
            if features.current.parcels == true {
                menuRow(icon: "shippingbox", label: "Отправить посылку") { afterAuth = .parcel; path.append(ProfileRoute.auth) }
                divider
            }
            if features.current.courierSignup == true {
                menuRow(icon: "bicycle", label: "Стать курьером") { afterAuth = .courier; path.append(ProfileRoute.auth) }
                divider
            }
            if features.current.cityFeed {
                menuRow(icon: "building.2", label: "Мой город") { path.append(ProfileRoute.cityFeed) }
                divider
            }
            if features.current.cityFind {
                menuRow(icon: "mappin.and.ellipse", label: "Найти товар в городе") { path.append(ProfileRoute.cityFind) }
                divider
            }
            menuRow(icon: "gift", label: "Подарочная карта") { path.append(ProfileRoute.gift) }
            divider
            menuRow(icon: "briefcase", label: "Вакансии") { path.append(ProfileRoute.jobs) }
            divider
            menuRow(icon: "heart", label: "Избранное") { path.append(ProfileRoute.favorites) }
            divider
            menuRow(icon: "questionmark.circle", label: "Частые вопросы") { path.append(ProfileRoute.support) }
            divider
            menuRow(icon: "doc.plaintext", label: "Правовые документы") { path.append(ProfileRoute.settings) }
            divider
            menuRow(icon: "gearshape", label: "Настройки") { path.append(ProfileRoute.settings) }
            divider
            menuRow(icon: "lifepreserver", label: "Поддержка") { path.append(ProfileRoute.support) }
            divider
            menuRow(icon: "info.circle", label: "О Yumurta") { path.append(ProfileRoute.about) }
        }
    }

    // ── Удаление аккаунта ──
    private var deleteAccountButton: some View {
        Button { if !deleting { askDeleteAccount() } } label: {
            // Пока читаем баланс (до 4 с) — «Проверяем…», чтобы не жали второй раз.
            Text(deleting ? "Удаляем аккаунт…" : (checkingWallet ? "Проверяем…" : "Удалить аккаунт"))
                .ymFont(13, weight: .semibold)
                .foregroundStyle(YMColor.statusCancel)
        }
        .disabled(deleting || checkingWallet)
        .padding(.top, YMSpace.md)
    }

    // ── Не залогинен ──
    private var loggedOut: some View {
        VStack(spacing: YMSpace.lg) {
            Text("👤").ymFont(48)
            Text("Вы не вошли").ymText(YMText.sectionTitle).foregroundStyle(YMUi.onHeader)
            Text("Войдите, чтобы видеть профиль, записи и избранное.")
                .ymText(YMText.description).foregroundStyle(YMUi.onHeader.opacity(0.7)).multilineTextAlignment(.center)
                .padding(.horizontal, YMSpace.xxxl)
            Button { Haptics.light(); path.append(ProfileRoute.auth) } label: {
                Text("Войти в аккаунт").frame(maxWidth: .infinity)
            }
            .buttonStyle(YMPrimaryButtonStyle())
            .padding(.horizontal, YMSpace.xxxl)
            .padding(.top, YMSpace.md)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
        .padding(.bottom, 34)
    }

    // ── Actions ──
    private func openAddresses() {
        if let cb = onOpenAddresses { cb() } else { path.append(ProfileRoute.addresses) }
    }
    private func openBookings() {
        if let cb = onOpenBookings { cb() } else { path.append(ProfileRoute.bookings) }
    }

    private func logout() {
        // Сначала запрос (с ещё живым токеном), потом локальный выход: раньше
        // signOut() успевал стереть токен до отправки, и сервер не знал, КТО
        // выходит, — сессия не закрывалась, push продолжали приходить сюда.
        // push_token — чтобы уведомления прежнего аккаунта сюда больше не шли.
        var body: [String: String] = Push.shared.fcmToken.map { ["push_token": $0] } ?? [:]
        // П-48 №2: сервер закрывает сессию по refresh-токену; читаем его ДО signOut (он стирает токены).
        if let rt = TokenStore.refresh, !rt.isEmpty { body["refresh_token"] = rt }
        let logoutBody = body
        Task {
            // Ждём ответ не дольше 3 секунд: без сети выход не должен «висеть».
            let req = Task { try? await API.shared.postVoid("api/v1/auth/logout", body: logoutBody) }
            // Раньше ждали через группу задач — а группа ждёт ВСЕХ детей, и выход
            // без сети висел до 40 с. Теперь ждём, что наступит раньше: ответ или
            // 3 секунды. Сам запрос не отменяем — он уже несёт токен и доведёт
            // выход на сервере (закрытие сессии, отвязку push) и после signOut.
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let once = ResumeOnce(c)
                Task { await req.value; once.fire() }
                Task { try? await Task.sleep(nanoseconds: 3_000_000_000); once.fire() }
            }
            session.signOut(clearLocalData: true)
            // Push-токен — отдельной отвязкой без входа, с досылкой при возврате, пока сервер не ответит
            // (выход без сети оставлял уведомления прежнего аккаунта на экране блокировки).
            Push.shared.markPendingUnbind()
            Push.shared.unregisterSilently()
            // Явный выход уже очистил корзину: что гость наберёт дальше, при
            // следующем входе (любым аккаунтом) не стираем (см. AuthLastUser).
            AuthLastUser.forget()
            profile = nil; BonusCardCache.code = nil; BonusCardCache.balance = nil
        }
    }

    /// Перед окном подтверждения читаем баланс кошелька (существующая ручка GET api/v1/wallet,
    /// не дольше 4 с): остаток предупреждаем, но сбой чтения удалению не мешает
    /// (App Store требует, чтобы удаление было доступно всегда).
    private func askDeleteAccount() {
        guard !deleting, !checkingWallet else { return }
        checkingWallet = true
        Task {
            let balance: Decimal? = await withTaskGroup(of: Decimal?.self) { group -> Decimal? in
                group.addTask {
                    let w: WalletInfo? = try? await API.shared.get("api/v1/wallet")
                    return w?.balance
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    return nil
                }
                let first: Decimal? = (await group.next()) ?? nil
                group.cancelAll()
                return first
            }
            await MainActor.run {
                deleteWalletNote = AccountDelete.walletWarning(balance)
                checkingWallet = false
                showDeleteConfirm = true
            }
        }
    }

    /// Письмо в поддержку о возврате остатка после удаления (тема по-русски кодируем сами: на iOS 16 URL(string:) с кириллицей — nil).
    private func writeSupportAfterDelete() {
        let subject = "Возврат остатка после удаления аккаунта"
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        if let url = URL(string: "mailto:\(AccountDelete.supportEmail)?subject=\(subject)") {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    private func deleteAccount() {
        // TODO(API): эндпоинт удаления аккаунта (напр. DELETE api/v1/profile) в контракте
        // ещё не подтверждён. Пока — graceful: пытаемся вызвать, при отсутствии просто выходим.
        guard !deleting else { return }
        deleting = true
        Task {
            // Маршрут удаления — DELETE /api/v1/account (routes/api_v1.php).
            // Раньше здесь стоял "api/v1/profile": такого метода у этого пути
            // нет, ошибка гасилась `try?`, и человека просто разлогинивало —
            // аккаунт и данные оставались на сервере. Для App Store это ещё и
            // невыполненное обещание «удалить аккаунт».
            // Ошибку больше не гасим: сервер отказывает (409 — активные заказы,
            // деньги на балансе) или нет сети, а человека молча разлогинивало,
            // и он считал аккаунт удалённым.
            do {
                let res = try await API.shared.deleteAccount()
                // А108: сервер удалил установки человека — дальше новый id установки.
                InstallInfo.renewDeviceId()
                await MainActor.run {
                    deleting = false; session.signOut(clearLocalData: true, accountDeleted: true); AuthLastUser.forget(); profile = nil
                    // wallet_left (А719): остаток не пропал — вернут по заявке; говорим об этом после выхода.
                    if let note = AccountDelete.walletLeftNote(res.walletLeft) { deleteDoneNote = note }
                }
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? "Не удалось удалить аккаунт"
                await MainActor.run { deleting = false; deleteError = msg }
            }
        }
    }

    private func load() async {
        var q: [String: String] = [:]
        // Город читаем здесь, до async let: дочерние задачи не трогают session.
        let parcelCity = session.cityId
        if let cid = session.cityId { q["city_id"] = String(cid) }
        let query = q
        // Шесть независимых запросов шли по очереди — на мобильной сети шапка и
        // счётчики появлялись через несколько секунд. Теперь параллельно.
        async let profileReq: Profile? = try? await API.shared.get("api/v1/profile")
        // Записи на услугу приходят в этом же списке (на сервере запись — это заказ),
        // но считаются отдельно, в счётчике «записи». Иначе один визит удваивал бы статистику.
        // Страница с meta: П-25 №2 (А62) — meta.total считает ВСЕ заказы, а не
        // первые 100 (у постоянного клиента счётчик застревал на 100).
        async let ordersReq: Page<Order>? = try? await API.shared.page("api/v1/orders", query: query)
        async let shopsReq: [Shop]? = try? await API.shared.list("api/v1/favorites")
        async let productsReq: [Product]? = try? await API.shared.list("api/v1/product-favorites")
        // П-21.3: записи постранично — счётчик по всем страницам, как в «Мои записи».
        async let apptsReq: [Appointment]? = try? await API.shared.allPages("api/v1/appointments", key: { (a: Appointment) in "\(a.id)-\(a.orderId ?? 0)" })
        // meta.unread — непрочитанные ВСЕГО (волна А3); на странице их максимум 20.
        // Старый сервер unread не присылает — считаем по первой странице, как раньше.
        async let notifReq: Page<AppNotification>? = try? await API.shared.page("api/v1/notifications")
        async let parcelReq = ParcelGate.flags(cityId: parcelCity)
        async let courierReq = CourierGate.check()

        // Сбой (метро, смена вкладки без сети) не стирает уже показанное: раньше
        // шапка превращалась в «Профиль» без телефона, а счётчики — в нули.
        let loaded = await profileReq
        if let p = loaded, session.isLoggedIn {
            profile = p
            BonusCardCache.code = p.clientCode
            BonusCardCache.balance = p.bonusBalance
            AuthLastUser.confirm(p.id)
        }
        profileFailed = loaded == nil
        let ordersPage = await ordersReq
        let favShops = await shopsReq
        let favProducts = await productsReq
        if let favShops, let favProducts {
            favCount = favShops.count + favProducts.count
        }
        let appts = await apptsReq
        if let appts {
            bookingsCount = appts.count
        }
        if let ordersPage {
            recentOrders = Array(ordersPage.items.filter { $0.isAppointment != true }.prefix(5))
            ordersCount = Self.ordersTotal(ordersPage, appointments: appts?.count)
        }
        let notifPage = await notifReq
        unreadNotifs = notifPage.map { p in p.meta?.unread ?? p.items.filter { !$0.read }.count } ?? 0
        let gate = await parcelReq
        if session.isLoggedIn { parcelCanSend = gate.canSend; hasParcels = gate.hasParcels }
        let courier = await courierReq
        if session.isLoggedIn { courierHasRecord = courier }
    }

    /// Видимость раздела посылок (после возврата к корню профиля — могли отправить).
    private func loadParcelGate() async {
        let city = session.cityId
        let gate = await ParcelGate.flags(cityId: city)
        if session.isLoggedIn { parcelCanSend = gate.canSend; hasParcels = gate.hasParcels }
    }

    /// Счётчик «заказы» без записей на услугу. Вся история на одной странице —
    /// считаем точно, как раньше. Страниц больше — meta.total (в нём и записи,
    /// отдельного счётчика сервер не даёт) минус записи; не меньше, чем видно
    /// на первой странице. Старый сервер без total — по странице.
    private static func ordersTotal(_ page: Page<Order>, appointments: Int?) -> Int {
        let shown = page.items.filter { $0.isAppointment != true }.count
        guard page.hasMore, let total = page.meta?.total else { return shown }
        let onPage = page.items.count - shown
        let appts = max(appointments ?? onPage, onPage)
        return max(total - appts, shown)
    }

    private func loadUnread() async {
        guard let p: Page<AppNotification> = try? await API.shared.page("api/v1/notifications") else { return }
        unreadNotifs = p.meta?.unread ?? p.items.filter { !$0.read }.count
    }

    /// Раздел, о котором просит push или строка ленты уведомлений (см. ProfilePushIntent).
    private func consumePushIntent() {
        guard let screen = ProfilePushIntent.take() else { return }
        // А5453: пост ленты читает и гость — вход не нужен.
        if case .cityPost(let postId) = screen {
            openCityPost(postId)
            return
        }
        // Круг Т: лента «Мой город» без поста (yumurta://feed) — её читает и гость; раздел выключен — главная.
        if case .cityFeed = screen {
            openCityFeedRoot()
            return
        }
        // Круг И: «Розыгрыши» читает и гость.
        if case .giveaways = screen {
            path.append(ProfileRoute.giveaways)
            return
        }
        guard session.isLoggedIn else {
            // А102: гостю — после входа (onChange(of: isLoggedIn)). Только переписка и посылка:
            // остальные разделы гостю, как раньше, не открываем.
            switch screen {
            case .ticket, .parcel, .purchase, .myReservations, .returns, .giftOpen, .myData, .adThread, .shopThread, .myAds, .cityMyPosts: pendingPush = screen
            // А104: лента после push о выигрыше в розыгрыше (гостем .notifications приходит только от него).
            case .notifications: pendingPush = screen
            default: break
            }
            return
        }
        openPush(screen)
    }

    /// Открыть раздел по push / строке ленты (только вошедшему).
    /// Push city_feed: пост ленты. Раздел выключен — вместо поста главная (профиль закрываем).
    private func openCityPost(_ id: Int) {
        Task {
            await features.refresh()
            // Нет сети — флаги неизвестны: открываем без проверки, экран сам обработает 404 feature_disabled.
            if features.current == .unknown || features.current.cityFeed {
                path.append(ProfileRoute.cityPost(id))
            } else {
                NavCoordinator.shared.profileOpen = false
            }
        }
    }

    /// Круг Т: лента «Мой город» (ссылка yumurta://feed без поста). Раздел выключен — главная.
    private func openCityFeedRoot() {
        Task {
            await features.refresh()
            if features.current == .unknown || features.current.cityFeed {
                path.append(ProfileRoute.cityFeed)
            } else {
                NavCoordinator.shared.profileOpen = false
            }
        }
    }

    /// Push gift: экран подарка. Раздел выключен — вместо него главная (профиль закрываем).
    private func openGift(_ id: Int) {
        Task {
            await features.refresh()
            if features.current == .unknown || features.current.gifts {
                path.append(ProfileRoute.giftDetail(id))
            } else {
                NavCoordinator.shared.profileOpen = false
            }
        }
    }

    /// Push chat_reply: комната и сообщение. Раздел выключен — вместо неё главная (профиль закрываем).
    private func openChat(room: Int, city: Int, message: Int) {
        Task {
            await features.refresh()
            guard features.current == .unknown || features.current.cityChat else {
                NavCoordinator.shared.profileOpen = false
                return
            }
            if ChatLive.isLive(roomId: room, cityId: city) {
                let info: [String: Int] = ["room": room, "city": city, "mid": message]
                NotificationCenter.default.post(name: .ymChatPushed, object: info)
            } else {
                path.append(ProfileRoute.chatRooms)
                path.append(ProfileRoute.chatRoom(room, city, message))
            }
        }
    }

    private func openPush(_ screen: ProfilePushIntent.Screen) {
        switch screen {
        case .wallet:        path.append(ProfileRoute.wallet)
        case .support:       path.append(ProfileRoute.support)
        case .bonuses:       path.append(ProfileRoute.bonuses)
        case .notifications: path.append(ProfileRoute.notifications)
        case .myReservations: path.append(ProfileRoute.myReservations)
        // П-95: push pd_request_* — «Мои данные»; уже открыт — только перечитываем.
        case .myData:
            if MyDataLive.open {
                NotificationCenter.default.post(name: .ymPDPushed, object: nil)
            } else {
                path.append(ProfileRoute.myData)
            }
        // Круг И: push ad_message — переписка (уже открыта — только перечитывается), ad_frozen — «Мои объявления».
        case .adThread(let id):
            if AdChatLive.openThreadId != id {
                path.append(ProfileRoute.adThreads)
                path.append(ProfileRoute.adThread(id))
            }
        // Круг Н: push shop_message — переписка с заведением (id <= 0 — сводный push без диалога: только список).
        case .shopThread(let id):
            if id <= 0 {
                path.append(ProfileRoute.shopThreads)
            } else if ShopChatLive.openThreadId != id {
                path.append(ProfileRoute.shopThreads)
                path.append(ProfileRoute.shopThread(id))
            }
        case .myAds: path.append(ProfileRoute.myAds)
        case .giveaways: path.append(ProfileRoute.giveaways)
        // Волна 2: push type=challenge — экран «Задания».
        case .challenges: path.append(ProfileRoute.challenges)
        // Круг Т: push «Пост скрыт из ленты» — «Мои посты» (там видна причина); как Android Push.kt:510.
        case .cityMyPosts: path.append(ProfileRoute.cityMyPosts)
        case .cityFeed: openCityFeedRoot()
        // Круг Г: push type=return — экран «Возвраты»; уже открыт — только перечитываем.
        case .returns:
            if ReturnsLive.open {
                NotificationCenter.default.post(name: .ymReturnPushed, object: nil)
            } else {
                path.append(ProfileRoute.returns)
            }
        case .cityPost(let id): openCityPost(id)
        case .giftOpen(let id): openGift(id)
        case .chatRoom(let rid, let cid, let mid): openChat(room: rid, city: cid, message: mid)
        // Push pool_parcel: карточка посылки. Она уже открыта — только перечитываем.
        case .parcel(let id):
            if ParcelLive.cardId == id {
                NotificationCenter.default.post(name: .ymParcelPushed, object: id)
            } else {
                path.append(ParcelRoute.detail(id))
            }
        // А97: карточка «Отправить посылку» на главной — тот же экран, что здесь.
        case .parcelNew:     path.append(ParcelRoute.send(nil))
        // А97: push pool_account — экран «Стать курьером». Уже открыт — только перечитываем.
        case .courier:
            if CourierLive.open {
                NotificationCenter.default.post(name: .ymCourierPushed, object: nil)
            } else {
                path.append(ProfileRoute.courier)
            }
        // А102: ответ поддержки — переписка этого обращения. Уже открыта — только перечитываем.
        // П-84: push store_purchase — карточка покупки.
        // Эта же карточка уже открыта — второй экземпляр не кладём (PurchaseLive).
        case .purchase(let id):
            if PurchaseLive.openId != id { path.append(ProfileRoute.purchase(id)) }
        case .ticket(let id):
            if SupportTicketLive.openId == id {
                NotificationCenter.default.post(name: .ymSupportPushed, object: id)
            } else {
                path.append(ProfileRoute.supportTicket(id))
            }
        }
    }
}

/// Какой раздел профиля открыть по push или из ленты уведомлений.
/// Ставит вызывающий (AppDelegate рядом с profileOpen = true, лента — прямо
/// из профиля), забирает ProfileView: при появлении и по уведомлению note.
/// Старше 15 с — не исполняется: иначе застрявшая просьба сработала бы
/// позже, когда человек сам откроет профиль.
/// Какая карточка покупки сейчас на экране (push по ней не кладёт второй экран).
enum PurchaseLive {
    static var openId: Int?
}

enum ProfilePushIntent {
    enum Screen { case wallet, support, bonuses, notifications, parcel(Int), parcelNew, courier, ticket(Int), purchase(Int), myReservations, returns, cityPost(Int), giftOpen(Int), chatRoom(Int, Int, Int), myData, adThread(Int), shopThread(Int), myAds, giveaways, cityFeed, cityMyPosts, challenges }   // Волна 2: challenges — push «Задание» (открывает экран заданий). Круг Т: cityFeed — лента (yumurta://feed), cityMyPosts — push «Пост скрыт»
    static let note = Notification.Name("ym.profilePushIntent")
    private static var pending: (screen: Screen, at: Date)?

    static func open(_ screen: Screen) {
        pending = (screen, Date())
        NotificationCenter.default.post(name: note, object: nil)
    }

    static func take() -> Screen? {
        guard let p = pending else { return nil }
        pending = nil
        return Date().timeIntervalSince(p.at) < 15 ? p.screen : nil
    }
}

/// Разделы профиля для NavigationPath (значения-маршруты).
private enum ProfileRoute: Hashable {
    case addresses, bookings, notifications, editProfile, settings, support
    case plus, loyalty, wallet, myAds, favorites, bonuses, referral, gift, jobs, applications, returns, auth
    case courier
    case supportTicket(Int)
    case shoppingLists
    case shoppingList(Int)
    case myReservations   // П-83.15: «Мои брони столиков»
    case purchases        // П-84: «Покупки»
    case purchase(Int)    // П-84: карточка покупки
    case cityFeed, cityMyPosts, cityFind, cityReservations   // А5453/А5454
    case cityPost(Int)    // push city_feed: пост ленты
    case gifts            // А5456: «Подарки»
    case chatRooms        // А5459: «Чат города»
    case chatRoom(Int, Int, Int)   // push chat_reply: комната, город, сообщение
    case giftDetail(Int)  // А5456: экран подарка (в т.ч. push gift)
    case myReviews        // П-95: «Мои отзывы»
    case myData           // П-95: «Мои данные» (152-ФЗ)
    case adThreads        // Круг И: «Сообщения по объявлениям»
    case adThread(Int)    // Круг И: переписка (push ad_message)
    case shopThreads      // Круг Н: «Сообщения заведениям»
    case shopThread(Int)  // Круг Н: переписка с заведением (push shop_message)
    case giveaways        // Круг И: «Розыгрыши»
    case about            // kM_ios_promos: «О Yumurta»
    case productAlerts    // Волна 2: «Подписки на товары»
    case challenges       // Волна 2: «Задания» (челленджи)
}

/// Опция темы ↔ значение @AppStorage(AppStorageKey.theme) ("system"|"light"|"dark").
private enum ThemeOption: CaseIterable {
    case system, light, dark
    var title: String { self == .system ? "Система" : self == .light ? "Светлая" : "Тёмная" }
    var storage: String { self == .system ? "system" : self == .light ? "light" : "dark" }
    var index: Int { self == .system ? 0 : self == .light ? 1 : 2 }

    init(storage: String) {
        switch storage {
        case "light": self = .light
        case "dark":  self = .dark
        default:      self = .system
        }
    }
    init(index: Int) {
        switch index {
        case 1:  self = .light
        case 2:  self = .dark
        default: self = .system
        }
    }
}

/// Продолжение, которое возобновляется ровно один раз (кто первый — ответ или таймер).
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Void, Never>?
    init(_ c: CheckedContinuation<Void, Never>) { cont = c }
    func fire() {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume()
    }
}
