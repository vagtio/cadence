import AppKit
import SwiftUI
import UniformTypeIdentifiers

final class LibraryUIState: ObservableObject {
  @Published var filter = ""
  @Published var hovered: String?
  @Published var dropTargeted = false
  @Published var pendingDelete: LibraryItem?
}

// MARK: - 曲库

struct LibraryPane: View {
  @EnvironmentObject var state: AppState
  @EnvironmentObject var library: LibraryStore
  @StateObject private var ui = LibraryUIState()

  private var visibleItems: [LibraryItem] {
    let query = ui.filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !query.isEmpty else { return library.items }
    return library.items.filter { item in
      [item.song.name, item.song.singer, item.song.album, item.filename]
        .contains { $0.lowercased().contains(query) }
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      Divider()
      content
    }
    .overlay {
      if ui.dropTargeted {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
          .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .fill(Color.accentColor.opacity(0.08))
          )
          .overlay(
            Label("松开以导入音频文件", systemImage: "plus.circle.fill")
              .font(.system(size: 14, weight: .semibold))
              .padding(12)
              .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
          )
          .padding(10)
          .allowsHitTesting(false)
      }
    }
    .onDrop(of: [.fileURL], isTargeted: $ui.dropTargeted) { providers in
      importDropped(providers)
    }
    .confirmationDialog(
      "删除「\(ui.pendingDelete?.song.name ?? "")」？",
      isPresented: Binding(
        get: { ui.pendingDelete != nil },
        set: { if !$0 { ui.pendingDelete = nil } }
      ),
      presenting: ui.pendingDelete
    ) { item in
      Button("删除记录和本地文件", role: .destructive) {
        library.remove(item)
        try? FileManager.default.removeItem(atPath: item.path)
        state.message = "已删除 \(item.song.name)"
        ui.pendingDelete = nil
      }
      Button("仅从曲库移除") {
        library.remove(item)
        state.message = "已从曲库移除 \(item.song.name)"
        ui.pendingDelete = nil
      }
      Button("取消", role: .cancel) { ui.pendingDelete = nil }
    } message: { item in
      Text("将同时删除磁盘上的文件：\(item.path)")
    }
  }

  private var header: some View {
    HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 2) {
        Text(library.items.isEmpty ? "还没有本地音乐" : "\(library.items.count) 首 · \(bytesText(library.totalBytes))")
          .font(.system(size: 12, weight: .medium))
        Text("下载完成的歌曲会自动收进曲库，也可以把音频文件拖进来")
          .font(.system(size: 10.5))
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 8)
      TextField("筛选曲库", text: $ui.filter)
        .textFieldStyle(.roundedBorder)
        .frame(width: 150)
      Button("播放文件…") { chooseFiles() }
        .controlSize(.small)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 9)
  }

  @ViewBuilder
  private var content: some View {
    if library.items.isEmpty {
      EmptyState(
        symbol: "music.note.list",
        tint: .accentColor,
        title: "曲库还是空的",
        message: "下载一首歌，或把本地音频拖到这个窗口（同时选中同名 .lrc 也可以），就能在这里离线播放。",
        action: ("播放文件…", { chooseFiles() })
      )
    } else if visibleItems.isEmpty {
      EmptyState(
        symbol: "line.3.horizontal.decrease.circle",
        tint: .secondary,
        title: "没有匹配的曲目",
        message: "换个筛选词试试。",
        action: nil
      )
    } else {
      List {
        ForEach(visibleItems) { item in
          LibraryRow(
            item: item,
            isHovered: ui.hovered == item.id,
            isPlaying: state.currentSong?.id == item.song.id && state.audio.isPlaying,
            onPlay: { if item.fileExists { state.play(item) } },
            onReveal: { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) },
            onDelete: { ui.pendingDelete = item }
          )
          .contentShape(Rectangle())
          .onHover { inside in
            if inside { ui.hovered = item.id } else if ui.hovered == item.id { ui.hovered = nil }
          }
          .gesture(
            TapGesture(count: 2).onEnded {
              if item.fileExists { state.play(item) }
            }
          )
          .contextMenu {
            Button("播放") { if item.fileExists { state.play(item) } }
              .disabled(!item.fileExists)
            Button("在 Finder 中显示") {
              NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            }
            Divider()
            Button("从曲库移除") { library.remove(item) }
            Button("删除记录和文件", role: .destructive) { ui.pendingDelete = item }
          }
        }
      }
      .listStyle(.inset)
    }
  }

  private func chooseFiles() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.message = "选择音频文件（可同时选择同名 .lrc 歌词）"
    panel.prompt = "导入"
    var types: [UTType] = [.audio]
    for ext in ["flac", "lrc", "ape", "alac"] {
      if let type = UTType(filenameExtension: ext) { types.append(type) }
    }
    panel.allowedContentTypes = types
    guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
    importURLs(panel.urls)
  }

  private func importDropped(_ providers: [NSItemProvider]) -> Bool {
    guard !providers.isEmpty else { return false }
    Task { @MainActor in
      var urls: [URL] = []
      for provider in providers {
        if let url = await Self.loadURL(from: provider) {
          urls.append(url)
        }
      }
      importURLs(urls)
    }
    return true
  }

  private func importURLs(_ urls: [URL]) {
    Task { @MainActor in
      let added = await library.importFiles(urls)
      if added.isEmpty {
        state.message = "没有找到可导入的音频文件"
      } else {
        state.message = "已导入 \(added.count) 首到曲库"
      }
    }
  }

  private static func loadURL(from provider: NSItemProvider) async -> URL? {
    await withCheckedContinuation { continuation in
      provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
        if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
          continuation.resume(returning: url)
        } else if let url = item as? URL {
          continuation.resume(returning: url)
        } else if let nsurl = item as? NSURL {
          continuation.resume(returning: nsurl as URL)
        } else {
          continuation.resume(returning: nil)
        }
      }
    }
  }

  private func bytesText(_ bytes: Int64) -> String {
    String(format: "%.1f MB", Double(bytes) / 1_048_576)
  }
}

struct LibraryRow: View {
  let item: LibraryItem
  let isHovered: Bool
  let isPlaying: Bool
  let onPlay: () -> Void
  let onReveal: () -> Void
  let onDelete: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      ArtworkView(song: item.song, size: 36, corner: 6, autoLoad: true)

      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 5) {
          Text(item.song.name)
            .font(.system(size: 13, weight: isPlaying ? .semibold : .regular))
            .foregroundStyle(isPlaying ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
            .lineLimit(1)
          PlatformBadge(platform: item.song.platform, compact: true)
          if isPlaying { EQBars(playing: true) }
        }
        HStack(spacing: 6) {
          Text(item.song.singer)
            .lineLimit(1)
          if !item.song.album.isEmpty {
            Text("·").foregroundStyle(.quaternary)
            Text(item.song.album).lineLimit(1)
          }
          if !item.fileExists {
            Text("文件已丢失")
              .foregroundStyle(Color.red.opacity(0.85))
          }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
      }
      .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)

      Text(item.qualityLabel)
        .font(.system(size: 10, weight: .medium).monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.07)))

      Text(item.sizeText)
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(.secondary)
        .frame(width: 62, alignment: .trailing)

      Text(item.dateText)
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(.tertiary)
        .frame(width: 104, alignment: .trailing)

      HStack(spacing: 6) {
        Button(action: onPlay) {
          Image(systemName: "play.fill").font(.system(size: 10))
        }
        .buttonStyle(.borderless)
        .disabled(!item.fileExists)
        .help("播放本地文件")
        Button(action: onReveal) {
          Image(systemName: "folder").font(.system(size: 11))
        }
        .buttonStyle(.borderless)
        .help("在 Finder 中显示")
        Button(action: onDelete) {
          Image(systemName: "trash").font(.system(size: 11))
        }
        .buttonStyle(.borderless)
        .help("删除")
      }
      .frame(width: 66, alignment: .trailing)
      .opacity(isHovered || isPlaying ? 1 : 0.35)
    }
    .padding(.vertical, 5)
    .padding(.horizontal, 2)
    .background(
      RoundedRectangle(cornerRadius: 6, style: .continuous)
        .fill(isHovered ? Color.primary.opacity(0.05) : Color.clear)
    )
  }
}

// MARK: - 正在播放

struct NowPlayingPane: View {
  @EnvironmentObject var state: AppState
  @EnvironmentObject var audio: AudioEngine

  var body: some View {
    if let song = state.currentSong {
      content(song)
    } else {
      EmptyState(
        symbol: "play.circle",
        tint: .accentColor,
        title: "还没有在播放的歌曲",
        message: "在搜索结果、曲库或歌单里选一首歌开始播放。",
        action: nil
      )
    }
  }

  private func content(_ song: Song) -> some View {
    HStack(alignment: .top, spacing: 28) {
      VStack(spacing: 14) {
        ArtworkView(song: song, size: 220, corner: 18, autoLoad: true)
        VStack(spacing: 4) {
          Text(song.name)
            .font(.system(size: 20, weight: .semibold))
            .multilineTextAlignment(.center)
            .lineLimit(2)
          Text(song.singer)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .lineLimit(1)
          if !song.album.isEmpty {
            Text(song.album)
              .font(.system(size: 11))
              .foregroundStyle(.tertiary)
              .lineLimit(1)
          }
        }
        HStack(spacing: 6) {
          PlatformBadge(platform: song.platform, compact: true)
          Text(state.activeQuality)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
        }
        HStack(spacing: 4) {
          Text(timeText(audio.position))
          Text("/")
            .foregroundStyle(.tertiary)
          Text(timeText(max(audio.duration, song.duration)))
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(.secondary)
      }
      .frame(width: 260)
      .padding(.top, 28)

      lyricsPane
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var lyricsPane: some View {
    ScrollViewReader { proxy in
      VStack(spacing: 0) {
        HStack {
          Text("歌词")
            .font(.system(size: 13, weight: .semibold))
          Spacer()
          if !state.lyrics.isEmpty {
            Button("回到当前行") { scrollToCurrent(proxy: proxy) }
              .controlSize(.small)
          }
        }
        .padding(.horizontal, 8)
        .padding(.top, 14)
        .padding(.bottom, 6)

        Divider()

        if state.lyrics.isEmpty {
          VStack(spacing: 6) {
            Image(systemName: "text.bubble")
              .font(.system(size: 22))
              .foregroundStyle(.tertiary)
            Text(state.currentSong == nil ? "未在播放" : "这首歌暂时没有歌词")
              .font(.system(size: 12))
              .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
              ForEach(Array(state.lyrics.enumerated()), id: \.element.id) { index, line in
                Button {
                  audio.seek(to: line.time)
                } label: {
                  Text(line.text)
                    .font(.system(size: index == state.lyricIndex ? 19 : 14,
                                  weight: index == state.lyricIndex ? .semibold : .regular))
                    .foregroundStyle(index == state.lyricIndex
                      ? AnyShapeStyle(Color.primary)
                      : AnyShapeStyle(Color.secondary.opacity(0.78)))
                    .multilineTextAlignment(.leading)
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击跳转到这一句")
                .id(line.id)
              }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 140)
          }
          .onChange(of: state.lyricIndex) { _ in
            scrollToCurrent(proxy: proxy)
          }
          .onChange(of: state.lyrics.count) { _ in
            if let first = state.lyrics.first {
              if let index = state.lyricIndex, state.lyrics.indices.contains(index) {
                proxy.scrollTo(state.lyrics[index].id, anchor: .center)
              } else {
                proxy.scrollTo(first.id, anchor: .top)
              }
            }
          }
        }
      }
    }
  }

  private func scrollToCurrent(proxy: ScrollViewProxy) {
    guard !state.lyrics.isEmpty else { return }
    let index = state.lyricIndex ?? 0
    let clamped = min(max(0, index), state.lyrics.count - 1)
    withAnimation(.easeInOut(duration: 0.25)) {
      proxy.scrollTo(state.lyrics[clamped].id, anchor: .center)
    }
  }

  private func timeText(_ seconds: TimeInterval) -> String {
    guard seconds.isFinite, seconds > 0 else { return "0:00" }
    let total = Int(seconds.rounded())
    return String(format: "%d:%02d", total / 60, total % 60)
  }
}
