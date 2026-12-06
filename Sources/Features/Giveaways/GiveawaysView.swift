//
//  GiveawaysView.swift — «Розыгрыши» (круг И): GET /api/v1/giveaways
//
//  Разделы «Идут сейчас» и «Итоги». Вход необязателен: с токеном сервер отмечает победы и отдаёт pickup_text.
//  Разбор — JSONSerialization (терпимо к типам); старый сервер (404/HTML) — понятное сообщение, не пустой экран.
//

import SwiftUI

struct GiveawayOngoing: Identifiable {
    let id: Int
    var title = ""
    var text = ""
    var rules: [String] = []
}

struct GiveawayWinner: Identifiable {
    let id: Int
    var place = 0
    var name = ""
}

struct GiveawayResult: Identifiable {
    var id = 0
    var title = ""
    var prize = ""
    var winnersCount = 0
    var participants = 0
    var drawnAt: String?
    var onlyApp = false
    var winners: [GiveawayWinner] = []
    var isWinner = false
    var myPlace: Int?
    var pickupText: String?

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        title = CityJSON.str(d["title"])
        prize = CityJSON.str(d["prize"])
        winnersCount = CityJSON.int(d["winners_count"])
        participants = CityJSON.int(d["participants"])
        drawnAt = CityJSON.optStr(d["drawn_at"])
        onlyApp = CityJSON.bool(d["only_app"])
        var i = 0
        for w in CityJSON.array(d["winners"]) {
            i += 1
            winners.append(GiveawayWinner(id: i, place: CityJSON.int(w["place"]), name: CityJSON.str(w["name"])))
        }
        myPlace = CityJSON.optInt(d["my_place"])
        isWinner = CityJSON.bool(d["is_winner"]) || (myPlace ?? 0) > 0
        pickupText = CityJSON.optStr(d["pickup_text"])
    }
}

@MainActor
final class GiveawaysModel: ObservableObject {
    @Published var ongoing: [GiveawayOngoing] = []
    @Published var results: [GiveawayResult] = []
    @Published var loading = true
    @Published var loadingMore = false
    @Published var error: String?
    private var page = 1
    private var pages = 1
    private var gen = 0

    func load() async {
        gen &+= 1
        let my = gen
        do {
            let r = try await CityAPI.call("GET", "api/v1/giveaways")
            guard my == gen else { return }
            var list: [GiveawayOngoing] = []
            var n = 0
            for o in CityJSON.array(r.data["ongoing"]) {
                n += 1
                var g = GiveawayOngoing(id: n)
                g.title = CityJSON.str(o["title"])
                g.text = CityJSON.str(o["text"])
                g.rules = (o["rules"] as? [Any] ?? []).map { CityJSON.str($0) }.filter { !$0.isEmpty }
                list.append(g)
            }
            ongoing = list
            results = CityJSON.array(r.data["results"]).map { GiveawayResult(json: $0) }.filter { $0.id > 0 }
            page = max(1, CityJSON.int(r.data["page"]))
            pages = max(1, CityJSON.int(r.data["pages"]))
            error = nil
        } catch is CancellationError {
        } catch {
            guard my == gen else { return }
            self.error = CityAPI.message(error)
        }
        if my == gen { loading = false }
    }

    func loadMoreIfNeeded(_ g: GiveawayResult) async {
        guard g.id == results.last?.id, page < pages, !loadingMore, !loading else { return }
        loadingMore = true
        defer { loadingMore = false }
        let my = gen
        do {
            let r = try await CityAPI.call("GET", "api/v1/giveaways", query: ["page": String(page + 1)])
            guard my == gen else { return }
            let known = Set(results.map { $0.id })
            let more = CityJSON.array(r.data["results"]).map { GiveawayResult(json: $0) }.filter { $0.id > 0 && !known.contains($0.id) }
            results.append(contentsOf: more)
            page = max(page + 1, CityJSON.int(r.data["page"]))
            pages = max(1, CityJSON.int(r.data["pages"]))
        } catch {
            // Страница не подгрузилась — повтор при следующей прокрутке.
        }
    }
}

struct GiveawaysView: View {
    @StateObject private var vm = GiveawaysModel()
    @ObservedObject private var session = Session.shared

    var body: some View {
        Group {
            if vm.loading {
                ProgressView().tint(YMColor.accent).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let e = vm.error, vm.ongoing.isEmpty, vm.results.isEmpty {
                ErrorRetryView(message: e) { Task { vm.loading = true; await vm.load() } }
            } else {
                content
            }
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Розыгрыши")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: session.isLoggedIn) { await vm.load() }
    }

    private var content: some View {
        ScrollView {
            // Круг У: LazyVStack — дозагрузка по onAppear идёт при прокрутке, а не всеми страницами сразу.
            LazyVStack(alignment: .leading, spacing: YMSpace.md) {
                if !vm.ongoing.isEmpty {
                    Text("Идут сейчас").font(YMFont.title3).foregroundStyle(YMColor.text)
                    ForEach(vm.ongoing) { ongoingCard($0) }
                }
                Text("Итоги").font(YMFont.title3).foregroundStyle(YMColor.text).padding(.top, YMSpace.sm)
                if vm.results.isEmpty {
                    Text("Итогов пока нет.").font(YMFont.callout).foregroundStyle(YMColor.muted)
                } else {
                    ForEach(vm.results) { g in
                        resultCard(g).onAppear { Task { await vm.loadMoreIfNeeded(g) } }
                    }
                    if vm.loadingMore { ProgressView().frame(maxWidth: .infinity).padding(YMSpace.md) }
                }
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
        }
        .refreshable { await vm.load() }
    }

    private func ongoingCard(_ g: GiveawayOngoing) -> some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            if !g.title.isEmpty { Text(g.title).font(YMFont.headline).foregroundStyle(YMColor.text) }
            if !g.text.isEmpty { Text(g.text).font(YMFont.body).foregroundStyle(YMColor.text) }
            ForEach(Array(g.rules.enumerated()), id: \.offset) { _, r in
                HStack(alignment: .top, spacing: 6) {
                    Text("•").font(YMFont.callout).foregroundStyle(YMColor.muted)
                    Text(r).font(YMFont.callout).foregroundStyle(YMColor.muted)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.lg)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous))
    }

    private func resultCard(_ g: GiveawayResult) -> some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            Text(g.title).font(YMFont.headline).foregroundStyle(YMColor.text)
            if !g.prize.isEmpty { Text("Приз: \(g.prize)").font(YMFont.body).foregroundStyle(YMColor.text) }
            Text(meta(g)).font(YMFont.caption).foregroundStyle(YMColor.muted)
            if g.onlyApp {
                Text("Только для пользователей приложения").font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            if g.isWinner {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Вы победили — \(g.myPlace ?? 1) место")
                        .font(YMFont.headline).foregroundStyle(YMColor.statusDone)
                    if let p = g.pickupText, !p.isEmpty {
                        Text(p).font(YMFont.callout).foregroundStyle(YMColor.text)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(YMSpace.md)
                .background(YMColor.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
            }
            ForEach(g.winners) { w in
                Text("\(w.place). \(w.name)").font(YMFont.callout).foregroundStyle(YMColor.text)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.lg)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous))
    }

    private func meta(_ g: GiveawayResult) -> String {
        var parts: [String] = []
        let d = DateFmt.short(g.drawnAt)
        if !d.isEmpty { parts.append(d) }
        if g.participants > 0 { parts.append("участников: \(g.participants)") }
        if g.winnersCount > 0 { parts.append("победителей: \(g.winnersCount)") }
        return parts.joined(separator: " · ")
    }
}
