import SwiftUI

// «Чат города» (П-90): поиск по комнате и экран «Скрытые жители». Открываются из меню комнаты (ChatRoomView).

// MARK: - Поиск по комнате

/// GET chat/rooms/{id}/search: запрос 2–64 знака, новые сверху, по 30; «Показать ещё» — before_id.
/// Тап по результату закрывает окно и ведёт к сообщению в ленте (onPick).
struct CityChatSearchSheet: View {
    let roomId: Int
    let cityId: Int?
    let onPick: (Int) -> Void
    let onClose: () -> Void

    @State private var query = ""
    @State private var results: [CityChatMessage] = []
    @State private var hasMore = false
    @State private var loading = false
    @State private var loadingMore = false
    @State private var error: String?
    /// Запрос, по которому сейчас показаны результаты (пустой — ещё не искали).
    @State private var searched = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchField
                content
            }
            .background(YMColor.bg.ignoresSafeArea())
            .navigationTitle("Поиск по комнате")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Закрыть") { onClose() }
                }
            }
        }
        .task(id: query) { await runSearch() }
    }

    private var trimmed: String {
        String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(YMColor.muted)
            TextField("Слово или фраза (от 2 знаков)", text: $query)
                .font(YMFont.body)
                .submitLabel(.search)
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(YMColor.muted)
                }
                .accessibilityLabel("Очистить")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
        .padding(YMSpace.lg)
    }

    @ViewBuilder
    private var content: some View {
        if let e = error {
            Text(e).font(YMFont.body).foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
                .padding(YMSpace.xl)
            Spacer(minLength: 0)
        } else if loading && results.isEmpty {
            ProgressView().padding(.top, YMSpace.xxl)
            Spacer(minLength: 0)
        } else if trimmed.count < 2 {
            Text("Введите хотя бы 2 знака")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
                .padding(.top, YMSpace.xl)
            Spacer(minLength: 0)
        } else if results.isEmpty && searched == trimmed {
            Text("Ничего не найдено")
                .font(YMFont.body).foregroundStyle(YMColor.muted)
                .padding(.top, YMSpace.xl)
            Spacer(minLength: 0)
        } else {
            resultsList
        }
    }

    private var resultsList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(results) { m in
                    resultRow(m)
                    Divider().padding(.leading, YMSpace.lg)
                }
                if hasMore {
                    Button { loadMore() } label: {
                        Text(loadingMore ? "Загружаем…" : "Показать ещё")
                            .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .disabled(loadingMore)
                }
            }
        }
    }

    private func resultRow(_ m: CityChatMessage) -> some View {
        Button { onPick(m.id) } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(m.mine ? "Вы" : m.author.name)
                        .font(YMFont.subhead).foregroundStyle(YMColor.text).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(m.timeLabel).font(YMFont.caption2).foregroundStyle(YMColor.muted)
                }
                Text(m.text ?? "")
                    .font(YMFont.body).foregroundStyle(YMColor.text)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
            .padding(.horizontal, YMSpace.lg).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Запросы

    private func runSearch() async {
        let q = trimmed
        guard q.count >= 2 else {
            results = []
            hasMore = false
            error = nil
            searched = ""
            loading = false
            return
        }
        // Пауза: пока человек печатает, .task(id:) отменяет прежний запрос — лишних обращений нет (лимит 20 в минуту).
        do { try await Task.sleep(nanoseconds: 450_000_000) } catch { return }
        loading = true
        do {
            let page = try await ChatAPI.search(roomId: roomId, cityId: cityId, query: q, beforeId: 0)
            results = page.messages
            hasMore = page.hasMore
            searched = q
            error = nil
        } catch {
            if Task.isCancelled { return }
            results = []
            hasMore = false
            self.error = CityAPI.message(error)
        }
        loading = false
    }

    private func loadMore() {
        guard hasMore, !loadingMore, let last = results.last?.id else { return }
        let q = searched
        guard !q.isEmpty else { return }
        loadingMore = true
        Task {
            await fetchMore(query: q, before: last)
        }
    }

    private func fetchMore(query q: String, before: Int) async {
        do {
            let page = try await ChatAPI.search(roomId: roomId, cityId: cityId, query: q, beforeId: before)
            // Запрос поменяли, пока шла загрузка, — страницу старого запроса не подмешиваем.
            if q == searched {
                let known = Set(results.map { $0.id })
                results.append(contentsOf: page.messages.filter { !known.contains($0.id) })
                hasMore = page.hasMore
            }
        } catch {
            self.error = CityAPI.message(error)
        }
        loadingMore = false
    }
}

// MARK: - Скрытые жители

/// GET chat/blocked: кого я скрыл. «Вернуть» — POST users/{id}/block {on:false}.
struct CityChatBlockedSheet: View {
    let onChanged: () -> Void
    let onClose: () -> Void

    @State private var users: [CityChatPerson] = []
    @State private var loading = true
    @State private var error: String?
    @State private var busyId: Int?

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(YMColor.bg.ignoresSafeArea())
                .navigationTitle("Скрытые жители")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("Закрыть") { onClose() }
                    }
                }
        }
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if loading && users.isEmpty {
            ProgressView().padding(.top, YMSpace.xxl)
        } else if let e = error, users.isEmpty {
            ErrorRetryView(message: e) { Task { await load() } }
                .padding(.top, YMSpace.xxl)
        } else if users.isEmpty {
            Text("Вы никого не скрывали")
                .font(YMFont.body).foregroundStyle(YMColor.muted)
                .padding(.top, YMSpace.xxl)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(users) { p in
                        row(p)
                        Divider().padding(.leading, 64)
                    }
                    if let e = error {
                        Text(e).font(YMFont.caption).foregroundStyle(Color.red).padding(YMSpace.lg)
                    }
                }
            }
        }
    }

    private func row(_ p: CityChatPerson) -> some View {
        HStack(spacing: 12) {
            CityChatAvatar(author: p.author, size: 36)
            Text(p.name).font(YMFont.body).foregroundStyle(YMColor.text).lineLimit(1)
            Spacer(minLength: 0)
            Button { restore(p) } label: {
                Text(busyId == p.id ? "…" : "Вернуть")
                    .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                    .frame(minWidth: 64, minHeight: 44)
            }
            .buttonStyle(.plain)
            .disabled(busyId != nil)
            .accessibilityLabel("Вернуть сообщения жителя \(p.name)")
        }
        .padding(.horizontal, YMSpace.lg).padding(.vertical, 4)
    }

    private func load() async {
        loading = true
        do {
            let list = try await ChatAPI.blocked()
            users = list
            error = nil
        } catch {
            if Task.isCancelled { return }
            self.error = CityAPI.message(error)
        }
        loading = false
    }

    private func restore(_ p: CityChatPerson) {
        guard busyId == nil else { return }
        busyId = p.id
        Task {
            await doRestore(p)
        }
    }

    private func doRestore(_ p: CityChatPerson) async {
        do {
            try await ChatAPI.block(userId: p.id, on: false)
            users.removeAll { $0.id == p.id }
            error = nil
            onChanged()
        } catch {
            self.error = CityAPI.message(error)
        }
        busyId = nil
    }
}
