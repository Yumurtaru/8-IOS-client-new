import SwiftUI
import PhotosUI

//
//  ProfileAvatarEditor.swift — «Фото профиля» в «Редактировать профиль» (П-94).
//  POST api/v1/profile/avatar (multipart, поле avatar, Bearer) → {avatar}.
//  Старый сервер без пути — покажет текст ошибки, профиль не меняется.
//

struct ProfileAvatarEditor: View {
    @Binding var avatar: String?
    let letter: String

    @State private var picked: PhotosPickerItem?
    @State private var busy = false
    @State private var message: String?
    @State private var isError = false

    var body: some View {
        HStack(spacing: YMSpace.lg) {
            ZStack {
                Circle().fill(YMUi.card).frame(width: 64, height: 64)
                Text(letter).ymFont(24, weight: .heavy).foregroundStyle(YMUi.textSecondary)
                if let url = API.imageURL(avatar) {
                    CachedAsyncImage(url: url, maxPixel: 220) { phase in
                        if let img = phase.image {
                            img.resizable().scaledToFill()
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: 64, height: 64)
                    .clipShape(Circle())
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                PhotosPicker(selection: $picked, matching: .images) {
                    Text(busy ? "Загружаем…" : "Сменить фото")
                        .font(YMFont.body).foregroundStyle(YMColor.accent)
                }
                .disabled(busy)
                .accessibilityLabel("Сменить фото профиля")
                if let m = message {
                    Text(m).font(YMFont.caption)
                        .foregroundStyle(isError ? YMColor.statusCancel : YMColor.statusDone)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .onChange(of: picked) { item in
            guard let item else { return }
            Task { await upload(item) }
        }
    }

    private func upload(_ item: PhotosPickerItem) async {
        if busy { return }
        busy = true
        message = nil
        defer { busy = false; picked = nil }
        guard let raw = try? await item.loadTransferable(type: Data.self) else {
            isError = true; message = "Не удалось открыть фото — выберите другое"
            return
        }
        // HEIC с камеры сервер не принимает — JPEG до 1024 px (аватару больше не нужно).
        let data = await Task.detached(priority: .userInitiated) { ImageUpload.jpeg(from: raw, maxSide: 1024) ?? raw }.value
        do {
            let path = try await API.shared.uploadAvatar(jpeg: data)
            if let p = path, !p.isEmpty { avatar = p }
            isError = false
            message = "Фото обновлено"
            Haptics.success()
        } catch {
            isError = true
            message = (error as? LocalizedError)?.errorDescription ?? "Не удалось загрузить фото"
        }
    }
}
