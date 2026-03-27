import Foundation

struct ExtractionEngine {
    let fm = FileManager.default
    let unityExtractor = UnityExtractor()
    let unrealExtractor = UnrealExtractor()

    // MARK: - Input Detection

    enum InputType {
        case unityPackage(URL)              // .unitypackage file
        case unityProject(URL)              // folder with Assets/ and .meta files
        case unrealProject(URL)             // folder with .uproject + Content/
        case zipArchive(URL)                // .zip to be extracted first
        case unknown(URL)
    }

    func detectInput(_ url: URL) -> InputType {
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)
        guard exists else { return .unknown(url) }

        if !isDir.boolValue {
            // It's a file
            switch url.pathExtension.lowercased() {
            case "unitypackage":
                return .unityPackage(url)
            case "zip":
                return .zipArchive(url)
            default:
                return .unknown(url)
            }
        }

        // It's a directory - detect project type
        let contents = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        let filenames = Set(contents.map { $0.lastPathComponent.lowercased() })
        let extensions = Set(contents.map { $0.pathExtension.lowercased() })

        // Check for Unreal (.uproject file)
        if extensions.contains("uproject") {
            return .unrealProject(url)
        }

        // Check for Unity project (Assets/ directory)
        if filenames.contains("assets") {
            // Verify it has .meta files (Unity signature)
            let assetsDir = url.appendingPathComponent("Assets")
            if fm.fileExists(atPath: assetsDir.path) {
                return .unityProject(url)
            }
        }

        // Check for Unreal content without .uproject (loose Content folder)
        if filenames.contains("content") {
            let contentDir = url.appendingPathComponent("Content")
            if fm.fileExists(atPath: contentDir.path) {
                let contentItems = (try? fm.contentsOfDirectory(at: contentDir, includingPropertiesForKeys: nil)) ?? []
                let hasUassets = contentItems.contains { $0.pathExtension.lowercased() == "uasset" }
                let hasSubdirs = contentItems.contains {
                    var d: ObjCBool = false
                    return fm.fileExists(atPath: $0.path, isDirectory: &d) && d.boolValue
                }
                if hasUassets || hasSubdirs {
                    return .unrealProject(url)
                }
            }
        }

        return .unknown(url)
    }

    func detectEngine(_ url: URL) -> SourceEngine {
        switch detectInput(url) {
        case .unityPackage, .unityProject: return .unity
        case .unrealProject: return .unreal
        case .zipArchive: return .unknown  // determined after extraction
        case .unknown: return .unknown
        }
    }

    // MARK: - Extraction

    func extract(
        url: URL,
        progress: @escaping (Double, String) -> Void
    ) throws -> ExtractionManifest {
        let input = detectInput(url)

        switch input {
        case .unityPackage(let packageURL):
            let outputDir = makeOutputDir(for: packageURL)
            return try unityExtractor.extract(
                packageURL: packageURL,
                outputDir: outputDir,
                progress: progress
            )

        case .unityProject(let projectDir):
            let outputDir = makeOutputDir(for: projectDir)
            return try unityExtractor.extractProject(
                projectDir: projectDir,
                outputDir: outputDir,
                progress: progress
            )

        case .unrealProject(let projectDir):
            let outputDir = makeOutputDir(for: projectDir)
            return try unrealExtractor.extract(
                projectDir: projectDir,
                outputDir: outputDir,
                progress: progress
            )

        case .zipArchive(let zipURL):
            return try extractZip(zipURL: zipURL, progress: progress)

        case .unknown(let url):
            throw ExtractionError.unsupportedFormat(
                "Cannot determine asset type for: \(url.lastPathComponent)"
            )
        }
    }

    // MARK: - ZIP Handling

    private func extractZip(
        zipURL: URL,
        progress: @escaping (Double, String) -> Void
    ) throws -> ExtractionManifest {
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("rverter_zip_\(UUID().uuidString)")
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        progress(0.05, "Extracting ZIP archive...")
        try Shell.run(
            "unzip -q -o \(shellEscape(zipURL.path)) -d \(shellEscape(tmpDir.path))"
        )

        // Find the actual content root (skip __MACOSX, find the meaningful directory)
        let extracted = try fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != "__MACOSX" && !$0.lastPathComponent.hasPrefix(".") }

        // If there's exactly one directory, descend into it
        let contentRoot: URL
        if extracted.count == 1 {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: extracted[0].path, isDirectory: &isDir), isDir.boolValue {
                contentRoot = extracted[0]
            } else {
                contentRoot = tmpDir
            }
        } else {
            contentRoot = tmpDir
        }

        // Check if the zip contained a .unitypackage
        let unityPackages = try fm.contentsOfDirectory(at: contentRoot, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "unitypackage" }
        if let pkg = unityPackages.first {
            let outputDir = makeOutputDir(for: zipURL)
            return try unityExtractor.extract(
                packageURL: pkg,
                outputDir: outputDir,
                progress: progress
            )
        }

        // Detect what's in the zip
        let innerInput = detectInput(contentRoot)
        let outputDir = makeOutputDir(for: zipURL)

        switch innerInput {
        case .unityProject:
            return try unityExtractor.extractProject(
                projectDir: contentRoot,
                outputDir: outputDir,
                progress: progress
            )
        case .unrealProject:
            return try unrealExtractor.extract(
                projectDir: contentRoot,
                outputDir: outputDir,
                progress: progress
            )
        default:
            // Generic extraction - just copy everything organized
            return try extractGeneric(
                sourceDir: contentRoot,
                outputDir: outputDir,
                sourceName: zipURL.lastPathComponent,
                progress: progress
            )
        }
    }

    // MARK: - Generic Extraction (for unrecognized structures)

    private func extractGeneric(
        sourceDir: URL,
        outputDir: URL,
        sourceName: String,
        progress: @escaping (Double, String) -> Void
    ) throws -> ExtractionManifest {
        progress(0.1, "Copying assets...")
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        // Copy everything
        let items = try fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: nil)
        for item in items {
            let dest = outputDir.appendingPathComponent(item.lastPathComponent)
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.copyItem(at: item, to: dest)
        }

        progress(0.6, "Cataloging assets...")

        var assetEntries: [AssetEntry] = []
        var categoriesMap: [String: [String]] = [:]
        var totalSize: Int64 = 0

        let enumerator = fm.enumerator(
            at: outputDir,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        )

        while let fileURL = enumerator?.nextObject() as? URL {
            guard let rv = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  rv.isRegularFile == true else { continue }

            let size = Int64(rv.fileSize ?? 0)
            let relativePath = fileURL.path.replacingOccurrences(of: outputDir.path + "/", with: "")

            if relativePath == "manifest.json" { continue }

            let category = AssetClassifier.classify(path: relativePath, engine: .unknown)
            let entry = AssetEntry(
                guid: nil,
                path: relativePath,
                category: category,
                fileSize: size,
                references: [],
                referencedBy: []
            )
            assetEntries.append(entry)
            categoriesMap[category.displayName, default: []].append(relativePath)
            totalSize += size
        }

        let manifest = ExtractionManifest(
            source: sourceName,
            engine: .unknown,
            extractedAt: Date(),
            totalAssets: assetEntries.count,
            totalSize: totalSize,
            assets: assetEntries,
            categories: categoriesMap
        )

        try manifest.write(to: outputDir.appendingPathComponent("manifest.json"))
        progress(1.0, "Done! \(assetEntries.count) assets extracted.")

        return manifest
    }

    // MARK: - Helpers

    /// Create output directory next to the source: <name>_extracted/
    func makeOutputDir(for sourceURL: URL) -> URL {
        let parent = sourceURL.deletingLastPathComponent()
        let name = sourceURL.deletingPathExtension().lastPathComponent
        let outputDir = parent.appendingPathComponent("\(name)_extracted")
        return outputDir
    }

    private func shellEscape(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
