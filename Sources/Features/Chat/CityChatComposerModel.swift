import SwiftUI

// «Чат города»: состояние поля ввода отдельно от ленты. Нажатие клавиши и тик «медленного режима»
// перерисовывают только тех, кто смотрит на composer, а не всю ленту сообщений.
// Черновик и id ответа переживают выход с экрана (UserDefaults по ключу комната+город).

@MainActor
final class CityChatComposerModel: ObservableObject {
    @Published var draft = "" {
        didSet { if draft != oldValue { draftChanged() } }
    }
    @Published var replyTo: CityChatMessage? {
        didSet { if replyTo?.id != oldValue?.id { persistReply() } }
    }
    @Published var editing: CityChatMessage?
    @Published private(set) var cooldown = 0
    /// Идёт сохранение правки (PATCH): «✕» в плашке и кнопка отправки отключены, чтобы ответ не затёр набранное.
    @Published var savingEdit = false

    /// Сервер не принимает больше 15 строк (после схлопывания пустых).
    nonisolated static let maxLines = 15
    /// П-90: лимит строк с сервера (limits.max_lines); до overview — прежние 15.
    var maxLinesLimit = CityChatComposerModel.maxLines
    /// П-90: подсказка «@» — жители по началу имени; пусто — не показываем.
    @Published var mentionHits: [CityChatPerson] = []
    /// П-90: выбранные из подсказки жители (уйдут в mention_ids, пока «@Имя» остаётся в тексте).
    var pickedMentions: [CityChatMention] = []

    /// Строк после схлопывания пустых (3+ переносов подряд сервер сводит к двум); пусто — 0.
    nonisolated static func lineCount(_ draft: String) -> Int {
        guard draft.contains("\n") else { return draft.isEmpty ? 0 : 1 }
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return t.isEmpty ? 0 : t.split(separator: "\n", omittingEmptySubsequences: false).count
    }

    /// Черновик, который был в поле до начала правки (вернуть при отмене / после сохранения).
    var savedDraft: String?
    /// Ответ, который был до начала правки (вернуть вместе с savedDraft).
    var savedReply: CityChatMessage?
    /// Задаёт модель комнаты: false — аккаунт сменился / вышли, в UserDefaults не пишем (чужое следующему).
    var ownerCheck: (@MainActor () -> Bool)?
    private var mayPersist: Bool { ownerCheck?() ?? true }

    private var draftKey: String?
    private var replyKey: String?
    private var saveTask: Task<Void, Never>?
    /// id ответа из прошлого запуска: сообщение подставит модель, когда история загрузится.
    private(set) var pendingReplyId = 0

    /// Привязка к комнате: восстановить черновик и id ответа.
    func configure(roomId: Int, cityKey: Int) {
        let dk = "\(CityChatCache.draftPrefix)\(roomId).\(cityKey)"
        let rk = "\(CityChatCache.replyPrefix)\(roomId).\(cityKey)"
        draftKey = nil   // пока восстанавливаем — не писать обратно
        replyKey = nil
        if let t = UserDefaults.standard.string(forKey: dk), !t.isEmpty { draft = t }
        pendingReplyId = UserDefaults.standard.integer(forKey: rk)
        draftKey = dk
        replyKey = rk
    }

    /// Сменился аккаунт: поле, ответ, правка и пауза прежнего человека — долой; черновик нового читаем заново.
    func resetForAccount(roomId: Int, cityKey: Int) {
        saveTask?.cancel()
        saveTask = nil
        draftKey = nil   // пока чистим — в UserDefaults ничего не пишем
        replyKey = nil
        editing = nil
        savedDraft = nil
        savedReply = nil
        replyTo = nil
        draft = ""
        pendingReplyId = 0
        savingEdit = false
        cooldown = 0
        mentionHits = []
        pickedMentions = []
        configure(roomId: roomId, cityKey: cityKey)
    }

    /// Дописать текст к черновику, который лежит в UserDefaults (экран закрыт, модель уже не владеет полем).
    func appendToStoredDraft(_ text: String) {
        guard let k = draftKey, mayPersist, !text.isEmpty else { return }
        let cur = UserDefaults.standard.string(forKey: k) ?? ""
        UserDefaults.standard.set(cur.isEmpty ? text : "\(cur)\n\(text)", forKey: k)
    }

    /// Ответ из прошлого запуска: найден среди загруженных — ставим, нет — забываем.
    func restoreReply(from list: [CityChatMessage]) {
        let id = pendingReplyId
        guard id > 0 else { return }
        pendingReplyId = 0
        if replyTo == nil, editing == nil, let m = list.first(where: { $0.id == id && !$0.isGone }) {
            replyTo = m
        } else if replyTo == nil {
            if let k = replyKey { UserDefaults.standard.removeObject(forKey: k) }
        }
    }

    func setCooldown(_ s: Int) {
        let v = max(0, s)
        if cooldown != v { cooldown = v }
    }

    // MARK: Черновик

    private func draftChanged() {
        // Текст правки в черновик не пишем — он принадлежит чужому сообщению.
        guard editing == nil, draftKey != nil, mayPersist else { return }
        saveTask?.cancel()
        let t: Task<Void, Never> = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
            guard let self else { return }
            self.persistDraftNow()
        }
        saveTask = t
    }

    func persistDraftNow() {
        guard let k = draftKey, mayPersist else { return }
        // Идёт правка: в черновик комнаты идёт то, что было в поле до неё (текст правки чужой).
        let value = editing == nil ? draft : (savedDraft ?? "")
        if value.isEmpty {
            UserDefaults.standard.removeObject(forKey: k)
        } else {
            UserDefaults.standard.set(value, forKey: k)
        }
    }

    private func persistReply() {
        guard let k = replyKey, mayPersist else { return }
        if let r = replyTo {
            UserDefaults.standard.set(r.id, forKey: k)
        } else {
            UserDefaults.standard.removeObject(forKey: k)
        }
    }
}
