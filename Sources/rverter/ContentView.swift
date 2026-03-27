import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var isTargeted = false
    @State private var jobs: [ExtractionJob] = []
    @State private var showOpenPanel = false
    private var appState = AppState.shared

    private let engine = ExtractionEngine()

    var body: some View {
        VStack(spacing: 0) {
            // Drop Zone
            dropZone
                .frame(minHeight: jobs.isEmpty ? 300 : 160)

            // Job List
            if !jobs.isEmpty {
                Divider()
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(jobs) { job in
                            JobRow(job: job)
                        }
                    }
                    .padding()
                }
            }
        }
        .frame(minWidth: 600, minHeight: 400)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: appState.pendingURLs) { _, urls in
            for url in urls {
                startExtraction(url: url)
            }
            appState.pendingURLs.removeAll()
        }
    }

    // MARK: - Drop Zone

    private var dropZone: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(isTargeted
                      ? Color.accentColor.opacity(0.1)
                      : Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(
                            style: StrokeStyle(lineWidth: 2.5, dash: [12, 6])
                        )
                        .foregroundColor(isTargeted ? .accentColor : .secondary.opacity(0.5))
                )

            VStack(spacing: 14) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.system(size: 44))
                    .foregroundColor(isTargeted ? .accentColor : .secondary)
                    .symbolEffect(.pulse, options: .repeating, isActive: isTargeted)

                Text("Drop Unity or Unreal assets")
                    .font(.title2.weight(.medium))
                    .foregroundColor(isTargeted ? .primary : .secondary)

                Text(".unitypackage  /  .uproject folder  /  .zip")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Button("or choose files...") {
                    openPanel()
                }
                .buttonStyle(.link)
            }
        }
        .padding()
        .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
            handleDrop(providers)
            return true
        }
    }

    // MARK: - File Handling

    private func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [
            UTType(filenameExtension: "unitypackage") ?? .data,
            .zip,
            .folder
        ]
        panel.message = "Select Unity packages, Unreal project folders, or ZIP archives"

        if panel.runModal() == .OK {
            for url in panel.urls {
                startExtraction(url: url)
            }
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) {
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { data, _ in
                guard let data = data as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                DispatchQueue.main.async {
                    startExtraction(url: url)
                }
            }
        }
    }

    private func startExtraction(url: URL) {
        let detected = engine.detectEngine(url)
        let job = ExtractionJob(
            sourceName: url.lastPathComponent,
            sourceURL: url,
            engine: detected
        )
        job.outputURL = engine.makeOutputDir(for: url)
        jobs.insert(job, at: 0)

        let eng = engine
        Task.detached {
            do {
                let manifest = try eng.extract(url: url) { progress, detail in
                    Task { @MainActor in
                        job.status = .extracting(progress: progress, detail: detail)
                    }
                }

                let catCounts = manifest.categories.mapValues { $0.count }

                Task { @MainActor in
                    job.status = .done(assetCount: manifest.totalAssets, categories: catCounts)
                }
            } catch {
                Task { @MainActor in
                    job.status = .failed(error.localizedDescription)
                }
            }
        }
    }
}

// MARK: - Job Row

struct JobRow: View {
    let job: ExtractionJob

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header
            HStack {
                Image(systemName: engineIcon)
                    .foregroundColor(engineColor)
                    .font(.title3)

                VStack(alignment: .leading, spacing: 2) {
                    Text(job.sourceName)
                        .font(.headline)
                        .lineLimit(1)
                    if let outputURL = job.outputURL {
                        Text(outputURL.path)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                statusBadge
            }

            // Progress or Results
            switch job.status {
            case .pending:
                EmptyView()

            case .extracting(let progress, let detail):
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: progress)
                        .tint(engineColor)
                    Text(detail)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

            case .done(_, let categories):
                categoriesGrid(categories)

            case .failed(let error):
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
                    .lineLimit(3)
            }
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .contextMenu {
            if case .done = job.status, let outputURL = job.outputURL {
                Button("Show in Finder") {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: outputURL.path)
                }
                Button("Open manifest.json") {
                    let manifest = outputURL.appendingPathComponent("manifest.json")
                    NSWorkspace.shared.open(manifest)
                }
            }
        }
    }

    private func categoriesGrid(_ categories: [String: Int]) -> some View {
        let sorted = categories.sorted { $0.value > $1.value }
        return FlowLayout(spacing: 6) {
            ForEach(sorted, id: \.key) { cat, count in
                HStack(spacing: 4) {
                    Image(systemName: categoryIcon(cat))
                        .font(.caption2)
                    Text("\(count) \(cat)")
                        .font(.caption)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(engineColor.opacity(0.12)))
                .foregroundColor(engineColor)
            }
        }
    }

    private var engineIcon: String {
        switch job.engine {
        case .unity: "cube.fill"
        case .unreal: "diamond.fill"
        case .unknown: "questionmark.folder.fill"
        }
    }

    private var engineColor: Color {
        switch job.engine {
        case .unity: .blue
        case .unreal: .orange
        case .unknown: .gray
        }
    }

    private var statusBadge: some View {
        Group {
            switch job.status {
            case .pending:
                Image(systemName: "clock")
                    .foregroundColor(.secondary)
            case .extracting:
                ProgressView()
                    .controlSize(.small)
            case .done(let count, _):
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("\(count)")
                        .font(.caption.bold())
                        .foregroundColor(.green)
                }
            case .failed:
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.red)
            }
        }
    }

    private func categoryIcon(_ category: String) -> String {
        switch category {
        case "Meshes": return "square.stack.3d.up.fill"
        case "Textures": return "photo.fill"
        case "Materials": return "paintpalette.fill"
        case "Shaders": return "wand.and.stars"
        case "Animations": return "figure.walk"
        case "Animator Controllers": return "gearshape.2.fill"
        case "Prefabs": return "cube.transparent.fill"
        case "Scenes": return "map.fill"
        case "Sounds": return "speaker.wave.3.fill"
        case "Fonts": return "textformat"
        case "Scripts": return "chevron.left.forwardslash.chevron.right"
        case "UI Elements": return "rectangle.on.rectangle"
        case "Blueprints": return "diamond.fill"
        case "Maps": return "map.fill"
        case "Particle Systems": return "sparkles"
        case "Physics Assets": return "atom"
        case "Skeletons": return "figure.stand"
        default: return "doc.fill"
        }
    }
}

// MARK: - Flow Layout

struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let result = layout(proposal: proposal, subviews: subviews)
        return result.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = layout(proposal: proposal, subviews: subviews)
        for (index, position) in result.positions.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + position.x, y: bounds.minY + position.y),
                proposal: .unspecified
            )
        }
    }

    private func layout(proposal: ProposedViewSize, subviews: Subviews) -> (size: CGSize, positions: [CGPoint]) {
        let maxWidth = proposal.width ?? .infinity
        var positions: [CGPoint] = []
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxX: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX + size.width > maxWidth && currentX > 0 {
                currentX = 0
                currentY += lineHeight + spacing
                lineHeight = 0
            }
            positions.append(CGPoint(x: currentX, y: currentY))
            lineHeight = max(lineHeight, size.height)
            currentX += size.width + spacing
            maxX = max(maxX, currentX)
        }

        return (CGSize(width: maxX, height: currentY + lineHeight), positions)
    }
}
