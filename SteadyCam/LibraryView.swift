import SwiftUI
import PhotosUI
import AVKit
import CoreTransferable
import UniformTypeIdentifiers

// MARK: - Modelo

struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(ext)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}

struct LibraryItem: Identifiable {
    enum Status: Equatable {
        case ready, processing(Double), done, failed(String)
    }
    let id = UUID()
    let url: URL
    var duration: Double
    var trimStart: Double = 0
    var trimEnd: Double
    var thumbnail: UIImage?
    var status: Status = .ready
    var resultURL: URL?

    var trimRange: CMTimeRange? {
        guard trimStart > 0.05 || trimEnd < duration - 0.05 else { return nil }
        let start = CMTime(seconds: trimStart, preferredTimescale: 600)
        let end = CMTime(seconds: trimEnd, preferredTimescale: 600)
        return CMTimeRange(start: start, end: end)
    }
}

@MainActor
final class LibraryModel: ObservableObject {
    @Published var items: [LibraryItem] = []
    @Published var isLoading = false
    @Published var isBusy = false
    /// Copias y resultados temporales: se borran al cerrar esta pantalla.
    private let files = FileBag()

    func load(_ picks: [PhotosPickerItem]) async {
        isLoading = true
        defer { isLoading = false }
        for pick in picks {
            guard let movie = try? await pick.loadTransferable(type: PickedMovie.self) else { continue }
            files.add(movie.url)
            let asset = AVURLAsset(url: movie.url)
            let duration = (try? await asset.load(.duration).seconds) ?? 0
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 300, height: 300)
            var thumb: UIImage?
            if let result = try? await generator.image(at: CMTime(seconds: min(1, duration / 2), preferredTimescale: 600)) {
                thumb = UIImage(cgImage: result.image)
            }
            items.append(LibraryItem(url: movie.url, duration: duration, trimEnd: duration, thumbnail: thumb))
        }
    }

    /// Mejora un solo vídeo. Solo se procesa uno a la vez.
    func process(_ id: UUID, options: ProcessOptions) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        await run(id, options: options)
    }

    private func run(_ id: UUID, options base: ProcessOptions) async {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items[index]
        if case .processing = item.status { return }
        update(id) { $0.status = .processing(0) }
        let job = Task { @MainActor () -> Void in
            let work = BackgroundWork(title: "Mejorando vídeo del carrete") { [weak self] in
                self?.current?.cancel()
            }
            do {
                var options = base
                options.trim = item.trimRange
                let result = try await VideoProcessor.process(input: item.url, options: options) { value in
                    Task { @MainActor in
                        // Un aviso que llega tarde no debe pisar el estado final.
                        self.update(id) { if case .processing = $0.status { $0.status = .processing(value) } }
                        work.update(value)
                    }
                }
                self.files.add(result)
                try await PhotoSaver.saveVideo(result)
                update(id) { $0.status = .done; $0.resultURL = result }
                work.finish(success: true)
            } catch is CancellationError {
                update(id) { $0.status = .failed("Cancelado. Vuelve a intentarlo con la app abierta.") }
                work.finish(success: false)
            } catch {
                update(id) { $0.status = .failed(error.localizedDescription) }
                work.finish(success: false)
            }
        }
        current = job
        await job.value
        current = nil
    }

    private var current: Task<Void, Never>?

    func processAll(options: ProcessOptions) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        for item in items where item.status != .done {
            await run(item.id, options: options)
        }
    }

    func remove(at offsets: IndexSet) {
        guard !isBusy else { return }
        for index in offsets {
            files.remove(items[index].url)
            if let result = items[index].resultURL { files.remove(result) }
        }
        items.remove(atOffsets: offsets)
    }

    private func update(_ id: UUID, _ change: (inout LibraryItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
    }
}

// MARK: - Lista

struct LibraryView: View {
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = LibraryModel()
    @State private var picks: [PhotosPickerItem] = []
    @State private var options = ProcessOptions()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    PhotosPicker(selection: $picks, maxSelectionCount: nil, matching: .videos) {
                        Label("Elegir vídeos del carrete", systemImage: "plus.circle.fill")
                    }
                } footer: {
                    Text("El vídeo mejorado se guarda como copia nueva en Fotos; el original no se toca.")
                }

                Section {
                    Toggle(isOn: $options.stabilize) { Label("Estabilizar", systemImage: "gyroscope") }
                    if options.stabilize && !options.followFace {
                        Picker("Intensidad", selection: $options.strength) {
                            ForEach(StabilizationStrength.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                    Toggle(isOn: $options.followFace) { Label("Seguir la cara (selfie)", systemImage: "person.crop.square") }
                    Toggle(isOn: $options.denoise) { Label("Modo noche (menos grano)", systemImage: "moon.stars") }
                    Toggle(isOn: $options.blurBackground) { Label("Desenfocar fondo", systemImage: "camera.aperture") }
                } header: {
                    Text("Mejoras")
                }

                if model.isLoading {
                    HStack { ProgressView(); Text("Cargando vídeos…").foregroundStyle(.secondary) }
                }

                if !model.items.isEmpty {
                    Section {
                        ForEach($model.items) { $item in
                            NavigationLink {
                                ItemDetailView(item: $item, model: model, options: options)
                            } label: {
                                ItemRow(item: item)
                            }
                            .deleteDisabled(model.isBusy)
                        }
                        .onDelete { model.remove(at: $0) }
                    } header: {
                        Text("Vídeos (\(model.items.count))")
                    }

                    Section {
                        Button {
                            Haptics.tap(settings.haptics)
                            Task { await model.processAll(options: options) }
                        } label: {
                            Label(model.items.count > 1 ? "Mejorar todos" : "Mejorar vídeo",
                                  systemImage: "wand.and.stars")
                                .frame(maxWidth: .infinity)
                                .font(.headline)
                        }
                        .disabled(model.isBusy || !hasAnyOption)
                    }
                }
            }
            .navigationTitle("Mejorar vídeos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { dismiss() }.disabled(model.isBusy)
                }
            }
            .onAppear { options.strength = settings.strength }
            .onChange(of: picks) { _, newPicks in
                guard !newPicks.isEmpty else { return }
                Task {
                    await model.load(newPicks)
                    picks = []
                }
            }
        }
        .interactiveDismissDisabled(model.isBusy)
    }

    private var hasAnyOption: Bool {
        options.stabilize || options.followFace || options.denoise || options.blurBackground
    }
}

struct ItemRow: View {
    let item: LibraryItem

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let thumb = item.thumbnail {
                    Image(uiImage: thumb).resizable().scaledToFill()
                } else {
                    Color.gray.opacity(0.3)
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 4) {
                Text(StatusView.format(item.trimEnd - item.trimStart))
                    .font(.headline).monospacedDigit()
                switch item.status {
                case .ready:
                    Text("Listo para mejorar").font(.caption).foregroundStyle(.secondary)
                case .processing(let p):
                    ProgressView(value: p)
                    Text("Procesando \(Int(p * 100)) %").font(.caption).foregroundStyle(.secondary)
                case .done:
                    Label("Guardado en Fotos", systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(Theme.accent)
                case .failed(let msg):
                    Text(msg).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
            }
        }
    }
}

// MARK: - Detalle: recortar y comparar

struct ItemDetailView: View {
    @Binding var item: LibraryItem
    @ObservedObject var model: LibraryModel
    let options: ProcessOptions
    @EnvironmentObject var settings: AppSettings

    @State private var originalPlayer = AVPlayer()
    @State private var resultPlayer = AVPlayer()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if item.status == .done, item.resultURL != nil {
                    Text("Antes / después").font(.headline)
                    VStack(spacing: 8) {
                        labeledPlayer(originalPlayer, "Original")
                        labeledPlayer(resultPlayer, "SteadyCam")
                    }
                    Button {
                        playBoth()
                    } label: {
                        Label("Reproducir los dos a la vez", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    VideoPlayer(player: originalPlayer)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    Text("Recortar duración").font(.headline)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Inicio: \(StatusView.format(item.trimStart))").font(.subheadline).monospacedDigit()
                        Slider(value: $item.trimStart, in: 0...max(0.1, item.duration)) { editing in
                            if !editing { seek(item.trimStart) }
                        }
                        Text("Final: \(StatusView.format(item.trimEnd))").font(.subheadline).monospacedDigit()
                        Slider(value: $item.trimEnd, in: 0...max(0.1, item.duration)) { editing in
                            if !editing { seek(item.trimEnd) }
                        }
                    }
                    .onChange(of: item.trimStart) { _, v in if v > item.trimEnd - 1 { item.trimStart = max(0, item.trimEnd - 1) } }
                    .onChange(of: item.trimEnd) { _, v in if v < item.trimStart + 1 { item.trimEnd = min(item.duration, item.trimStart + 1) } }

                    switch item.status {
                    case .processing(let p):
                        ProgressView(value: p) { Text("Procesando \(Int(p * 100)) %") }
                    case .failed(let msg):
                        Text(msg).foregroundStyle(.red)
                        processButton
                    default:
                        processButton
                    }
                }
            }
            .padding()
        }
        .navigationTitle("Vídeo")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            originalPlayer.replaceCurrentItem(with: AVPlayerItem(url: item.url))
            if let r = item.resultURL { resultPlayer.replaceCurrentItem(with: AVPlayerItem(url: r)) }
        }
        .onChange(of: item.resultURL) { _, url in
            if let url { resultPlayer.replaceCurrentItem(with: AVPlayerItem(url: url)) }
        }
        .onDisappear {
            originalPlayer.pause()
            resultPlayer.pause()
        }
    }

    private var processButton: some View {
        Button {
            Haptics.tap(settings.haptics)
            Task { await model.process(item.id, options: options) }
        } label: {
            Label("Mejorar vídeo", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(model.isBusy || !hasAnyOption)
    }

    private var hasAnyOption: Bool {
        options.stabilize || options.followFace || options.denoise || options.blurBackground
    }

    private func labeledPlayer(_ player: AVPlayer, _ title: String) -> some View {
        VideoPlayer(player: player)
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(alignment: .topLeading) {
                Text(title).font(.caption.weight(.bold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(8)
            }
    }

    private func seek(_ seconds: Double) {
        originalPlayer.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func playBoth() {
        let start = CMTime(seconds: item.trimStart, preferredTimescale: 600)
        originalPlayer.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
        resultPlayer.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        originalPlayer.isMuted = true
        originalPlayer.play()
        resultPlayer.play()
    }
}
