import Foundation

struct UnityExtractor {
    let fm = FileManager.default

    /// Extract a .unitypackage to outputDir, preserving paths and GUID relationships
    func extract(
        packageURL: URL,
        outputDir: URL,
        progress: @escaping (Double, String) -> Void
    ) throws -> ExtractionManifest {
        // 1. Create temp dir for tar extraction
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("rverter_\(UUID().uuidString)")
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        progress(0.05, "Extracting archive...")
        try Shell.run(
            "tar xzf \(shellEscape(packageURL.path)) -C \(shellEscape(tmpDir.path))"
        )

        // 2. Enumerate GUID directories
        let guidDirs = try fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil)
            .filter { url in
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
            }

        let total = Double(guidDirs.count)
        guard total > 0 else {
            throw ExtractionError.missingContent("No asset entries found in package")
        }

        // 3. Build GUID → path mapping and extract files
        var guidToPath: [String: String] = [:]  // guid -> reconstructed path
        var guidToCategory: [String: AssetCategory] = [:]
        var guidToSize: [String: Int64] = [:]
        var extractedCount = 0

        progress(0.1, "Reconstructing \(Int(total)) assets...")

        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        for (index, guidDir) in guidDirs.enumerated() {
            let guid = guidDir.lastPathComponent
            let pathnameFile = guidDir.appendingPathComponent("pathname")
            let assetFile = guidDir.appendingPathComponent("asset")
            let metaFile = guidDir.appendingPathComponent("asset.meta")
            let previewFile = guidDir.appendingPathComponent("preview.png")

            // Read pathname (first line only — format has trailing metadata)
            guard fm.fileExists(atPath: pathnameFile.path),
                  let pathData = fm.contents(atPath: pathnameFile.path),
                  let rawPath = String(data: pathData, encoding: .utf8),
                  let assetPath = rawPath
                    .components(separatedBy: .newlines)
                    .first?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\0", with: ""),
                  !assetPath.isEmpty else {
                continue
            }

            guidToPath[guid] = assetPath
            let category = AssetClassifier.classify(path: assetPath, engine: .unity)
            guidToCategory[guid] = category

            // Reconstruct the file at its original path
            let destPath = outputDir.appendingPathComponent(assetPath)
            let destDir = destPath.deletingLastPathComponent()
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

            // Copy actual asset data
            if fm.fileExists(atPath: assetFile.path) {
                if fm.fileExists(atPath: destPath.path) {
                    try fm.removeItem(at: destPath)
                }
                try fm.copyItem(at: assetFile, to: destPath)

                let attrs = try fm.attributesOfItem(atPath: assetFile.path)
                guidToSize[guid] = (attrs[.size] as? Int64) ?? 0
                extractedCount += 1
            }

            // Copy .meta file alongside
            if fm.fileExists(atPath: metaFile.path) {
                let metaDest = URL(fileURLWithPath: destPath.path + ".meta")
                if fm.fileExists(atPath: metaDest.path) {
                    try fm.removeItem(at: metaDest)
                }
                try fm.copyItem(at: metaFile, to: metaDest)
            }

            // Copy preview to .previews/ directory
            if fm.fileExists(atPath: previewFile.path) {
                let previewDir = outputDir.appendingPathComponent(".previews")
                try fm.createDirectory(at: previewDir, withIntermediateDirectories: true)
                let previewDest = previewDir.appendingPathComponent("\(guid).png")
                if fm.fileExists(atPath: previewDest.path) {
                    try fm.removeItem(at: previewDest)
                }
                try fm.copyItem(at: previewFile, to: previewDest)
            }

            let pct = 0.1 + 0.6 * (Double(index + 1) / total)
            if index % 50 == 0 {
                progress(pct, "Extracted \(extractedCount)/\(Int(total)) assets...")
            }
        }

        // 4. Build reference graph by scanning text-based assets
        progress(0.75, "Analyzing references...")
        let guidRegex = try! NSRegularExpression(
            pattern: #"guid:\s*([0-9a-f]{32})"#,
            options: []
        )

        var referencesMap: [String: Set<String>] = [:]  // guid -> set of referenced guids
        var referencedByMap: [String: Set<String>] = [:]

        let textExtensions: Set<String> = [
            "prefab", "unity", "mat", "controller", "overridecontroller",
            "asset", "anim", "mask", "flare", "guiskin", "fontsettings",
            "physicmaterial", "cubemap", "lighting", "shadergraph",
            "terrainlayer", "brush", "preset", "playable", "signal",
            "spriteatlas", "spriteatlasv2", "renderTexture"
        ]

        for (guid, path) in guidToPath {
            let ext = (path as NSString).pathExtension.lowercased()
            guard textExtensions.contains(ext) else { continue }

            let filePath = outputDir.appendingPathComponent(path)
            guard let data = fm.contents(atPath: filePath.path),
                  let content = String(data: data, encoding: .utf8) else { continue }

            let range = NSRange(content.startIndex..., in: content)
            let matches = guidRegex.matches(in: content, range: range)

            var refs = Set<String>()
            for match in matches {
                if let r = Range(match.range(at: 1), in: content) {
                    let refGuid = String(content[r])
                    if refGuid != guid && guidToPath[refGuid] != nil {
                        refs.insert(refGuid)
                    }
                }
            }

            if !refs.isEmpty {
                referencesMap[guid] = refs
                for ref in refs {
                    referencedByMap[ref, default: []].insert(guid)
                }
            }
        }

        // 5. Build manifest
        progress(0.9, "Writing manifest...")

        var assetEntries: [AssetEntry] = []
        var categoriesMap: [String: [String]] = [:]

        for (guid, path) in guidToPath.sorted(by: { $0.value < $1.value }) {
            let category = guidToCategory[guid] ?? .other
            let entry = AssetEntry(
                guid: guid,
                path: path,
                category: category,
                fileSize: guidToSize[guid] ?? 0,
                references: Array(referencesMap[guid] ?? []).sorted(),
                referencedBy: Array(referencedByMap[guid] ?? []).sorted()
            )
            assetEntries.append(entry)
            categoriesMap[category.displayName, default: []].append(path)
        }

        let totalSize = guidToSize.values.reduce(0, +)

        let manifest = ExtractionManifest(
            source: packageURL.lastPathComponent,
            engine: .unity,
            extractedAt: Date(),
            totalAssets: extractedCount,
            totalSize: totalSize,
            assets: assetEntries,
            categories: categoriesMap
        )

        try manifest.write(to: outputDir.appendingPathComponent("manifest.json"))

        // Batch-convert all prefabs
        progress(0.90, "Converting prefabs...")
        let convertedCount = batchConvertPrefabs(
            guidToPath: guidToPath,
            extractedDir: outputDir,
            outputDir: outputDir.appendingPathComponent("converted")
        )

        // Convert ShaderGraphs → GLSL
        progress(0.94, "Converting shaders to GLSL...")
        let shaderCount = convertShaderGraphs(extractedDir: outputDir)

        // Convert .mat files → common JSON
        progress(0.97, "Converting materials...")
        let matCount = convertMaterials(extractedDir: outputDir)

        var parts: [String] = ["\(extractedCount) assets"]
        if convertedCount > 0 { parts.append("\(convertedCount) prefabs") }
        if shaderCount > 0 { parts.append("\(shaderCount) shaders→GLSL") }
        if matCount > 0 { parts.append("\(matCount) materials→JSON") }
        progress(1.0, "Done! " + parts.joined(separator: ", ") + ".")

        return manifest
    }

    /// Batch-convert all prefabs in the extracted package
    private func batchConvertPrefabs(
        guidToPath: [String: String],
        extractedDir: URL,
        outputDir: URL
    ) -> Int {
        let converter = PrefabConverter()
        var count = 0

        let prefabs = guidToPath.filter { $0.value.hasSuffix(".prefab") }
        guard !prefabs.isEmpty else { return 0 }

        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        for (_, path) in prefabs {
            let prefabURL = extractedDir.appendingPathComponent(path)
            guard let yaml = try? String(contentsOf: prefabURL, encoding: .utf8) else { continue }

            do {
                _ = try converter.convert(
                    prefabPath: path,
                    prefabYAML: yaml,
                    extractedDir: extractedDir,
                    guidToPath: guidToPath,
                    outputDir: outputDir
                ) { _, _ in }
                count += 1
            } catch {
                continue
            }
        }

        return count
    }

    /// Extract a Unity project folder (already unpacked, e.g. from a zip)
    func extractProject(
        projectDir: URL,
        outputDir: URL,
        progress: @escaping (Double, String) -> Void
    ) throws -> ExtractionManifest {
        let assetsDir = projectDir.appendingPathComponent("Assets")
        guard fm.fileExists(atPath: assetsDir.path) else {
            throw ExtractionError.missingContent("No Assets/ directory found in Unity project")
        }

        progress(0.1, "Copying Unity project assets...")
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        // Copy the Assets directory
        let destAssets = outputDir.appendingPathComponent("Assets")
        if fm.fileExists(atPath: destAssets.path) {
            try fm.removeItem(at: destAssets)
        }
        try fm.copyItem(at: assetsDir, to: destAssets)

        // Copy ProjectSettings if present
        let settingsDir = projectDir.appendingPathComponent("ProjectSettings")
        if fm.fileExists(atPath: settingsDir.path) {
            let destSettings = outputDir.appendingPathComponent("ProjectSettings")
            if fm.fileExists(atPath: destSettings.path) {
                try fm.removeItem(at: destSettings)
            }
            try fm.copyItem(at: settingsDir, to: destSettings)
        }

        progress(0.5, "Scanning assets...")

        // Build manifest by scanning files
        var assetEntries: [AssetEntry] = []
        var categoriesMap: [String: [String]] = [:]
        var totalSize: Int64 = 0

        let guidRegex = try! NSRegularExpression(
            pattern: #"guid:\s*([0-9a-f]{32})"#,
            options: []
        )

        // Map guid from .meta files
        var guidToPath: [String: String] = [:]
        let enumerator = fm.enumerator(at: destAssets, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        var allFiles: [(URL, Int64)] = []

        while let fileURL = enumerator?.nextObject() as? URL {
            guard let resourceValues = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  resourceValues.isRegularFile == true else { continue }

            let size = Int64(resourceValues.fileSize ?? 0)
            let relativePath = fileURL.path.replacingOccurrences(of: outputDir.path + "/", with: "")
            allFiles.append((fileURL, size))

            // Read GUID from .meta files
            if fileURL.pathExtension == "meta" {
                if let content = try? String(contentsOf: fileURL, encoding: .utf8) {
                    let range = NSRange(content.startIndex..., in: content)
                    if let match = guidRegex.firstMatch(in: content, range: range),
                       let r = Range(match.range(at: 1), in: content) {
                        let guid = String(content[r])
                        let assetPath = String(relativePath.dropLast(5)) // remove .meta
                        guidToPath[guid] = assetPath
                    }
                }
                continue // don't count .meta as an asset
            }

            let category = AssetClassifier.classify(path: relativePath, engine: .unity)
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

        progress(0.9, "Writing manifest...")

        let manifest = ExtractionManifest(
            source: projectDir.lastPathComponent,
            engine: .unity,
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

    /// Convert Unity ShaderGraph files → GLSL via Python tool
    private func convertShaderGraphs(extractedDir: URL) -> Int {
        let toolsDir = findToolsDir()
        guard let toolsDir else { return 0 }
        let script = toolsDir.appendingPathComponent("unity_shadergraph_to_glsl.py").path
        guard fm.fileExists(atPath: script) else { return 0 }

        // Find all .shadergraph files in extracted dir
        let shaderDir = extractedDir.path
        let outDir = extractedDir.appendingPathComponent("shaders_glsl").path
        do {
            let output = try Shell.run(
                "/opt/homebrew/bin/python3 \(shellEscape(script)) --batch \(shellEscape(shaderDir)) \(shellEscape(outDir))"
            )
            if let range = output.range(of: #""converted": (\d+)"#, options: .regularExpression),
               let numStr = output[range].split(separator: ":").last?
                .trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)),
               let count = Int(numStr) {
                return count
            }
        } catch { }
        return 0
    }

    /// Convert Unity .mat files → common material JSON via Python tool
    private func convertMaterials(extractedDir: URL) -> Int {
        let toolsDir = findToolsDir()
        guard let toolsDir else { return 0 }
        let script = toolsDir.appendingPathComponent("unity_material_converter.py").path
        guard fm.fileExists(atPath: script) else { return 0 }

        // Find directory containing .mat files
        let matDir = extractedDir.path
        let outDir = extractedDir.appendingPathComponent("materials_json").path
        do {
            let output = try Shell.run(
                "/opt/homebrew/bin/python3 \(shellEscape(script)) --batch \(shellEscape(matDir)) \(shellEscape(outDir))"
            )
            if let range = output.range(of: #""converted": (\d+)"#, options: .regularExpression),
               let numStr = output[range].split(separator: ":").last?
                .trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)),
               let count = Int(numStr) {
                return count
            }
        } catch { }
        return 0
    }

    private func findToolsDir() -> URL? {
        let candidates = [
            Bundle.main.resourcePath.map { $0 + "/tools" },
            Optional(Bundle.main.bundlePath + "/../tools"),
            Optional(Bundle.main.bundlePath + "/../../tools"),
            Optional(fm.currentDirectoryPath + "/tools"),
            Optional("/Users/sandrakessler/projects/Games/rverter/tools"),
        ].compactMap { $0 }
        for path in candidates {
            let url = URL(fileURLWithPath: path)
            if fm.fileExists(atPath: url.appendingPathComponent("uasset_parser.py").path) {
                return url
            }
        }
        return nil
    }

    private func shellEscape(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
