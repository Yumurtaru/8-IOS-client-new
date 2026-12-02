import SwiftUI
import PhotosUI
import UIKit

// Круг К: фото к заявке на возврат (до 5). Выбор — PhotosPicker, перед отправкой
// каждое фото сжимается в JPEG (ImageUpload, как в объявлениях и чате).

/// Элемент списка, содержимое которого не важно (photos_failed — тексты или объекты): считаем только число.
private struct ReturnSkipItem: Decodable {
    init(from decoder: Decoder) throws {}
}

/// Ответ POST api/v1/returns: photos_saved — число сохранённых (может прийти строкой; нет — старый сервер),
/// photos_failed — на сервере список ошибок (или число): считаем количество.
struct ReturnCreatedResp: Decodable {
    let photosSaved: Int?
    let photosFailed: Int

    private enum CodingKeys: String, CodingKey { case photosSaved, photosFailed }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let n = (try? c.decodeIfPresent(Int.self, forKey: .photosSaved)) ?? nil {
            photosSaved = max(0, n)
        } else if let t = (try? c.decodeIfPresent(String.self, forKey: .photosSaved)) ?? nil,
                  let n = Int(t.trimmingCharacters(in: .whitespaces)) {
            photosSaved = max(0, n)
        } else {
            photosSaved = nil
        }
        if let n = (try? c.decodeIfPresent(Int.self, forKey: .photosFailed)) ?? nil {
            photosFailed = max(0, n)
        } else if let a = (try? c.decodeIfPresent([ReturnSkipItem].self, forKey: .photosFailed)) ?? nil {
            photosFailed = a.count
        } else {
            photosFailed = 0
        }
    }

    /// Текст для экрана «Заявка отправлена» (nil — все фото на месте). sent — сколько фото отправили.
    func photosNote(sent: Int) -> String? {
        guard sent > 0 else { return nil }
        if let saved = photosSaved {
            let lost = max(0, sent - saved)
            return lost > 0 ? "Не удалось загрузить \(lost) фото — заявка отправлена без них" : nil
        }
        // Нет photos_saved — старый сервер; но если он прислал список неудач, говорим по нему.
        if photosFailed > 0 { return "Не удалось загрузить \(photosFailed) фото — заявка отправлена без них" }
        return "Фото не прикрепились — сервер их пока не принимает. Заявка отправлена"
    }
}

/// Суммарный размер фото в запросе не больше ~6 МБ: иначе пережимаем сильнее (сторона и качество).
enum ReturnPhotoSize {
    static let limit = 6 * 1024 * 1024

    static func total(_ photos: [Data]) -> Int {
        photos.reduce(0) { $0 + $1.count }
    }

    /// Предел для пережатия: post_max_bytes сервера минус ~10% на поля и границы; нет данных — 6 МБ; 0 — без предела.
    static func cap(postMax: Int?) -> Int {
        guard let n = postMax else { return ReturnPhotoSize.limit }
        if n == 0 { return Int.max }
        return max(256 * 1024, n - n / 10)
    }

    static func fit(_ photos: [Data], limit: Int = ReturnPhotoSize.limit) async -> [Data] {
        if total(photos) <= limit { return photos }
        return await Task.detached(priority: .userInitiated) { () -> [Data] in
            let steps: [(CGFloat, CGFloat)] = [(1600, 0.7), (1280, 0.6), (1024, 0.5), (800, 0.45)]
            var cur = photos
            for step in steps {
                var next: [Data] = []
                for p in photos {
                    next.append(ImageUpload.jpeg(from: p, maxSide: step.0, quality: step.1) ?? p)
                }
                cur = next
                if ReturnPhotoSize.total(cur) <= limit { break }
            }
            return cur
        }.value
    }
}

/// Подготовленное к отправке фото: сжатый JPEG и маленькая копия для превью.
struct ReturnPhotoDraft: Identifiable {
    let id = UUID()
    let data: Data
    let thumbData: Data
}

/// Блок «Фото» формы возврата: «Добавить фото», превью с крестиком.
struct ReturnPhotosField: View {
    @Binding var drafts: [ReturnPhotoDraft]
    @Binding var loading: Bool
    /// Идёт отправка / ждём повтор — состав фото менять нельзя (тело повтора то же).
    let locked: Bool

    static let limit = 5

    @State private var picked: [PhotosPickerItem] = []
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            if !drafts.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: YMSpace.sm) {
                        ForEach(drafts) { d in
                            thumb(d)
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.trailing, 6)
                }
            }
            if drafts.count < Self.limit {
                PhotosPicker(selection: $picked, maxSelectionCount: Self.limit - drafts.count, matching: .images) {
                    Label("Добавить фото", systemImage: "camera")
                }
                .disabled(locked || loading)
            }
            if loading {
                HStack(spacing: 8) {
                    ProgressView().tint(YMColor.accent)
                    Text("Готовим фото…").font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
            }
            if let note {
                Text(note).font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
            }
            Text("До \(Self.limit) фото — покажут магазину, что не так с заказом")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
        }
        .onChange(of: picked) { items in
            guard !items.isEmpty else { return }
            Task { await load(items) }
        }
    }

    @ViewBuilder
    private func thumb(_ d: ReturnPhotoDraft) -> some View {
        ZStack(alignment: .topTrailing) {
            if let ui = UIImage(data: d.thumbData) {
                Image(uiImage: ui)
                    .resizable().aspectRatio(contentMode: .fill)
                    .frame(width: 84, height: 84)
                    .clipShape(RoundedRectangle(cornerRadius: YMRadius.chip, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: YMRadius.chip, style: .continuous)
                    .fill(YMColor.surface2).frame(width: 84, height: 84)
            }
            Button {
                remove(d)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .ymIcon(20)
                    .foregroundStyle(.white, YMColor.statusCancel)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Убрать фото")
            .disabled(locked)
            .offset(x: 6, y: -6)
        }
    }

    private func remove(_ d: ReturnPhotoDraft) {
        guard !locked else { return }
        drafts.removeAll { $0.id == d.id }
        note = nil
    }

    @MainActor
    private func load(_ items: [PhotosPickerItem]) async {
        loading = true
        note = nil
        defer { loading = false; picked = [] }
        var unreadable = 0
        for item in items {
            if drafts.count >= Self.limit { break }
            guard let raw = try? await item.loadTransferable(type: Data.self) else { unreadable += 1; continue }
            // Камера снимает в HEIC, сервер его не принимает — шлём JPEG; сжатие не на главном потоке.
            let made: (Data, Data)? = await Task.detached(priority: .userInitiated) { () -> (Data, Data)? in
                guard let full = ImageUpload.jpeg(from: raw),
                      let small = ImageUpload.jpeg(from: full, maxSide: 240, quality: 0.6) else { return nil }
                return (full, small)
            }.value
            guard let pair = made else { unreadable += 1; continue }
            drafts.append(ReturnPhotoDraft(data: pair.0, thumbData: pair.1))
        }
        if unreadable > 0 { note = "Не удалось открыть фото: \(unreadable). Выберите другое" }
    }
}
