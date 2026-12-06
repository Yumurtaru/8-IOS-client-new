//
//  GiftCardsMineView.swift — «Мои подарочные карты» (круг И)
//
//  GET  api/v1/profile/gift-cards            — карты, привязанные к аккаунту (деньги — строки "0.00", Decimal);
//  POST api/v1/profile/gift-cards/activate   {code} — 404 / 422 / 409 / 429: текст сервера.
//  Ручек нет (старый сервер) — экран говорит об этом, остальное приложение не затронуто.
//

import SwiftUI

struct GiftCardShopRef: Codable, Hashable {
    @LenientInt var id: Int?
    var name: String?
    var slug: String?
}

struct MineGiftCard: Identifiable, Hashable {
    var code = ""
    var amount: Decimal?
    var balance: Decimal?
    var status = "active"
    var expiresAt: String?
    var shopName: String?
    var id: String { code }

    init(json d: [String: Any]) {
        code = CityJSON.str(d["code"])
        amount = CityJSON.decimal(d["amount"])
        balance = CityJSON.decimal(d["balance"])
        let st = CityJSON.str(d["status"])
        status = st.isEmpty ? "active" : st
        expiresAt = CityJSON.optStr(d["expires_at"])
        if let s = CityJSON.dict(d["shop"]) { shopName = CityJSON.optStr(s["name"]) }
    }
}

@MainActor
final class GiftCardsMineModel: ObservableObject {
    @Published var cards: [MineGiftCard] = []
    @Published var loading = true
    @Published var error: String?
    @Published var code = ""
    @Published var activating = false
    @Published var result: (text: String, ok: Bool)?

    func load() async {
        do {
            // Ответ — массив в data: CityAPI кладёт его под ключом только для объектов, поэтому читаем сырой конверт.
            let raw = try await API.shared.raw("GET", "api/v1/profile/gift-cards", json: nil, query: [:])
            guard (200..<300).contains(raw.status) else {
                _ = try CityAPI.parse(raw.status, raw.data, path: "api/v1/profile/gift-cards")
                return
            }
            let root = (try? JSONSerialization.jsonObject(with: raw.data)) as? [String: Any]
            cards = CityJSON.array(root?["data"]).map { MineGiftCard(json: $0) }.filter { !$0.code.isEmpty }
            error = nil
        } catch is CancellationError {
        } catch {
            if cards.isEmpty { self.error = CityAPI.message(error) }
        }
        loading = false
    }

    func activate() async {
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty, !activating else { return }
        activating = true
        result = nil
        defer { activating = false }
        do {
            _ = try await CityAPI.call("POST", "api/v1/profile/gift-cards/activate", body: ["code": c])
            Haptics.success()
            result = ("Карта привязана к вашему аккаунту", true)
            code = ""
            await load()
        } catch is CancellationError {
        } catch {
            Haptics.error()
            result = (CityAPI.message(error), false)
        }
    }
}

struct GiftCardsMineView: View {
    @StateObject private var vm = GiftCardsMineModel()
    @ObservedObject private var session = Session.shared
    /// Круг Х: код показан открыто только у одной карты и только 30 с.
    @State private var revealedId: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: YMSpace.md) {
                if !session.isLoggedIn {
                    Text("Войдите, чтобы увидеть свои подарочные карты")
                        .font(YMFont.body).foregroundStyle(YMColor.muted)
                } else {
                    activateBlock
                    if vm.loading {
                        ProgressView().tint(YMColor.accent).frame(maxWidth: .infinity).padding(YMSpace.xl)
                    } else if let e = vm.error {
                        Text(e).font(YMFont.callout).foregroundStyle(YMColor.statusCancel)
                    } else if vm.cards.isEmpty {
                        Text("Привязанных карт пока нет. Введите код карты выше.")
                            .font(YMFont.callout).foregroundStyle(YMColor.muted)
                    } else {
                        ForEach(vm.cards) { cardRow($0) }
                    }
                }
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Мои подарочные карты")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: session.isLoggedIn) { if session.isLoggedIn { await vm.load() } else { vm.loading = false } }
        .refreshable { await vm.load() }
        .task(id: revealedId) {
            guard revealedId != nil else { return }
            try? await Task.sleep(nanoseconds: GiftCodeMask.revealSeconds * 1_000_000_000)
            if !Task.isCancelled { revealedId = nil }
        }
        .sensitiveContent()
    }

    private var activateBlock: some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            Text("Код карты").font(YMFont.title3).foregroundStyle(YMColor.text)
            TextField("Код карты", text: $vm.code)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .font(YMFont.body).foregroundStyle(YMColor.text)
                .padding(.horizontal, YMSpace.md)
                .frame(height: 50)
                .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
            if let r = vm.result {
                Text(r.text).font(YMFont.callout)
                    .foregroundStyle(r.ok ? YMColor.statusDone : YMColor.statusCancel)
            }
            Button {
                Haptics.light()
                Task { await vm.activate() }
            } label: {
                Group {
                    if vm.activating { ProgressView().tint(YMColor.onAccent) }
                    else { Text("Активировать карту").font(YMFont.headline) }
                }
                .foregroundStyle(YMColor.onAccent)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(YMColor.accent, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(vm.activating || vm.code.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func cardRow(_ c: MineGiftCard) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(GiftCodeMask.text(c.code, revealed: revealedId == c.code))
                    .font(YMFont.headline).foregroundStyle(YMColor.text)
                Spacer(minLength: 8)
                Button(revealedId == c.code ? "Скрыть" : "Показать") {
                    revealedId = revealedId == c.code ? nil : c.code
                }
                .font(YMFont.callout).foregroundStyle(YMColor.accent)
            }
            Text("Остаток \(Money.format(c.balance ?? 0))").font(YMFont.body).foregroundStyle(YMColor.accent)
            if let n = c.shopName, !n.isEmpty {
                Text("Можно потратить: \(n)").font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            if let e = c.expiresAt, !e.isEmpty {
                Text("Действует до \(DateFmt.short(e))").font(YMFont.caption).foregroundStyle(YMColor.muted)
            } else {
                Text("Бессрочно").font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.lg)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous))
    }
}
