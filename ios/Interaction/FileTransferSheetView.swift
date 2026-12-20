import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import CoreTransferable
import KoalaShared

enum FileTransferPresentation {
    static var preferredLocale: Locale {
        Locale(identifier: Locale.preferredLanguages.first ?? "zh_Hans")
    }

    static func statusText(_ item: PhoneFileTransferItem) -> String {
        let direction = item.direction == .upload ? String(localized: "发到 Mac") : String(localized: "从 Mac 下载")
        switch item.state {
        case .waitingForConnection:
            return String(localized: "\(direction) · 等待连接")
        case .queued:
            return String(localized: "\(direction) · 排队中")
        case .transferring:
            let path = item.path?.localizedTitle ?? String(localized: "当前链路")
            let speed = byteCount(UInt64(max(0, item.bytesPerSecond)))
            return "\(direction) · \(Int(item.progress * 100))% · \(speed)/s · \(path)"
        case .completed:
            return item.direction == .upload ? String(localized: "已发到 Mac · 校验一致") : String(localized: "已保存 · 校验一致")
        case .failed(let reason):
            return "\(direction) · \(reason)"
        case .cancelled:
            return String(localized: "\(direction) · 已取消")
        }
    }

    static func byteCount(_ count: UInt64, locale: Locale = preferredLocale) -> String {
        let cappedCount = Int64(min(count, UInt64(Int64.max)))
        return ByteCountFormatStyle(
            style: .file,
            allowedUnits: .all,
            spellsOutZero: false,
            includesActualByteCount: false,
            locale: locale
        ).format(cappedCount)
    }

    static func date(_ nanoseconds: Int64, locale: Locale = preferredLocale) -> String {
        let date = Date(timeIntervalSince1970: Double(nanoseconds) / 1_000_000_000)
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale))
    }
}

public struct FileTransferSheetView: View {
    @ObservedObject public var controller: PhoneFileTransferController
    @Environment(\.dismiss) private var dismiss
    @State private var showsDocumentPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var activityItem: ActivityItem?

    public init(controller: PhoneFileTransferController) {
        self.controller = controller
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.pageBackground.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        uploadSection
                        remoteSection
                        transferSection
                    }
                    .padding(18)
                }
            }
            .navigationTitle("文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(DesignSystem.Colors.primaryText)
                }
            }
            .onAppear { controller.refreshRemoteFiles() }
            .sheet(isPresented: $showsDocumentPicker) {
                FileDocumentPicker { urls in
                    controller.enqueueIncomingFiles(urls, sourceFilesAreOwnedCopies: true)
                } onFailure: {
                    controller.reportImportFailure(String(localized: "无法读取或拷贝所选文件"))
                }
            }
            .sheet(item: $activityItem) { item in
                FileActivityView(url: item.url)
            }
        }
    }

    private var uploadSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            KoalaSectionHeader("发到 Mac")
            VStack(spacing: 0) {
                Button(action: { showsDocumentPicker = true }) {
                    Text("从『文件』选择…")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(KoalaSecondaryButtonStyle())
                .padding(12)
                KoalaDivider()
                PhotosPicker(
                    selection: $selectedPhotoItems,
                    maxSelectionCount: 0,
                    matching: .any(of: [.images, .videos])
                ) {
                    Text("从照片选择…")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(KoalaSecondaryButtonStyle())
                .padding(12)
            }
            .koalaCard(padding: 0)
            if let importError = controller.importError {
                Text(importError)
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(DesignSystem.Colors.secondaryText)
            }
        }
        .onChange(of: selectedPhotoItems) {
            let items = selectedPhotoItems
            guard !items.isEmpty else { return }
            selectedPhotoItems = []
            controller.reportImportFailure(nil)
            Task {
                var urls: [URL] = []
                for item in items {
                    if let url = await Self.loadPhotoURL(from: item) {
                        urls.append(url)
                    }
                }
                if urls.count == items.count {
                    controller.enqueueIncomingFiles(urls, sourceFilesAreOwnedCopies: true)
                } else {
                    controller.reportImportFailure(String(localized: "无法读取或拷贝照片原始文件"))
                }
            }
        }
    }

    private var remoteSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                KoalaSectionHeader("从 Mac 取文件")
                Spacer()
                Button("刷新") { controller.refreshRemoteFiles() }
                    .font(DesignSystem.Typography.caption)
            }
            VStack(spacing: 0) {
                if let error = controller.remoteListError {
                    Text(error)
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.secondaryText)
                        .padding(14)
                } else if controller.remoteFiles.isEmpty {
                    Text("Mac 的「发到手机」目录暂无文件")
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.tertiaryText)
                        .padding(14)
                } else {
                    ForEach(Array(controller.remoteFiles.enumerated()), id: \.element.name) { index, entry in
                        if index > 0 { KoalaDivider() }
                        Button {
                            controller.download(entry)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.name)
                                        .font(DesignSystem.Typography.body)
                                        .foregroundStyle(DesignSystem.Colors.primaryText)
                                        .lineLimit(1)
                                    Text("\(FileTransferPresentation.byteCount(entry.size)) · \(FileTransferPresentation.date(entry.modificationTimestampNanoseconds))")
                                        .font(DesignSystem.Typography.caption)
                                        .foregroundStyle(DesignSystem.Colors.tertiaryText)
                                }
                                Spacer()
                                Image(systemName: "arrow.down.circle")
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .koalaCard(padding: 0)
        }
    }

    private var transferSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            KoalaSectionHeader("传输")
            VStack(spacing: 0) {
                if controller.items.isEmpty {
                    Text("暂无传输")
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.tertiaryText)
                        .padding(14)
                } else {
                    ForEach(Array(controller.items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { KoalaDivider() }
                        transferRow(item)
                    }
                }
            }
            .koalaCard(padding: 0)
        }
    }

    private func transferRow(_ item: PhoneFileTransferItem) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(item.name)
                    .font(DesignSystem.Typography.body)
                    .foregroundStyle(DesignSystem.Colors.primaryText)
                    .lineLimit(1)
                Spacer()
                if [.waitingForConnection, .queued, .transferring].contains(item.state) {
                    Button("取消") { controller.cancel(identifier: item.id) }
                        .font(DesignSystem.Typography.caption)
                }
                if item.direction == .download, item.state == .completed, let url = item.localFileURL {
                    Button("分享…") { activityItem = ActivityItem(url: url) }
                        .font(DesignSystem.Typography.caption)
                }
            }
            if item.state == .transferring {
                ProgressView(value: item.progress)
            }
            Text(FileTransferPresentation.statusText(item))
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(DesignSystem.Colors.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if item.direction == .download, item.state == .completed {
                Text("可在「文件」App › 我的 iPhone › Koala 中找到")
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(DesignSystem.Colors.tertiaryText)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private static func loadPhotoURL(from item: PhotosPickerItem) async -> URL? {
        if let file = try? await item.loadTransferable(type: PhotoPickedFile.self) { return file.url }
        if let image = try? await item.loadTransferable(type: PhotoPickedImage.self) { return image.url }
        if let movie = try? await item.loadTransferable(type: PhotoPickedMovie.self) { return movie.url }
        return nil
    }
}

private struct PhotoPickedFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .item) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            // The provider owns `received.file`; copy before this import callback returns.
            PhotoPickedFile(url: try ExternalFileImporter.copyToOwnedTemporaryDirectory(received.file))
        }
    }
}

private struct PhotoPickedImage: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            PhotoPickedImage(url: try ExternalFileImporter.copyToOwnedTemporaryDirectory(received.file))
        }
    }
}

private struct PhotoPickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            PhotoPickedMovie(url: try ExternalFileImporter.copyToOwnedTemporaryDirectory(received.file))
        }
    }
}

private struct ActivityItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct FileActivityView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct FileDocumentPicker: UIViewControllerRepresentable {
    let onSelection: ([URL]) -> Void
    let onFailure: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onSelection: onSelection, onFailure: onFailure) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onSelection: ([URL]) -> Void
        let onFailure: () -> Void
        init(onSelection: @escaping ([URL]) -> Void, onFailure: @escaping () -> Void) {
            self.onSelection = onSelection
            self.onFailure = onFailure
        }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            do {
                // asCopy URLs live in <tmp>/<bundleID>-Inbox; copy to owned storage and remove Inbox originals.
                let ownedURLs = try ExternalFileImporter.copyAllToOwnedTemporaryDirectory(urls)
                onSelection(ownedURLs)
            } catch {
                onFailure()
            }
        }
    }
}
