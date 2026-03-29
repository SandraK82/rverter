import Foundation

struct UnrealExtractor {
    let fm = FileManager.default

    /// Extract an Unreal project folder, organizing assets and building a manifest
    func extract(
        projectDir: URL,
        outputDir: URL,
        progress: @escaping (Double, String) -> Void
    ) throws -> ExtractionManifest {
        // Find .uproject file
        let contents = try fm.contentsOfDirectory(at: projectDir, includingPropertiesForKeys: nil)
        let uprojectFile = contents.first { $0.pathExtension == "uproject" }

        progress(0.05, "Scanning Unreal project...")

        // Detect Content directory - handle both normal and backslash-path cases
        var contentDir = projectDir.appendingPathComponent("Content")
        var hasBackslashPaths = false

        if !fm.fileExists(atPath: contentDir.path) {
            // Check for Windows-style backslash paths (extracted from zips on different OS)
            let items = try fm.contentsOfDirectory(at: projectDir, includingPropertiesForKeys: nil)
            if let backslashContent = items.first(where: {
                $0.lastPathComponent.contains("Content\\") || $0.lastPathComponent == "Content"
            }) {
                contentDir = backslashContent
                hasBackslashPaths = true
            } else {
                throw ExtractionError.missingContent(
                    "No Content/ directory found in Unreal project at \(projectDir.path)"
                )
            }
        }

        progress(0.1, "Copying project structure...")
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        // Copy Content/
        let destContent = outputDir.appendingPathComponent("Content")
        if fm.fileExists(atPath: destContent.path) {
            try fm.removeItem(at: destContent)
        }

        if hasBackslashPaths {
            // Need to fix backslash paths during copy
            try copyFixingPaths(from: contentDir, to: destContent, progress: progress)
        } else {
            try fm.copyItem(at: contentDir, to: destContent)
        }

        // Copy Config/ if present
        let configDir = projectDir.appendingPathComponent("Config")
        if fm.fileExists(atPath: configDir.path) {
            let destConfig = outputDir.appendingPathComponent("Config")
            if fm.fileExists(atPath: destConfig.path) {
                try fm.removeItem(at: destConfig)
            }
            try fm.copyItem(at: configDir, to: destConfig)
        }

        // Copy .uproject file
        if let uprojectFile {
            let dest = outputDir.appendingPathComponent(uprojectFile.lastPathComponent)
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.copyItem(at: uprojectFile, to: dest)
        }

        progress(0.5, "Cataloging assets...")

        // Scan and categorize all assets
        var assetEntries: [AssetEntry] = []
        var categoriesMap: [String: [String]] = [:]
        var totalSize: Int64 = 0

        let enumerator = fm.enumerator(
            at: destContent,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        )

        while let fileURL = enumerator?.nextObject() as? URL {
            guard let resourceValues = try? fileURL.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey]
            ), resourceValues.isRegularFile == true else { continue }

            let size = Int64(resourceValues.fileSize ?? 0)
            let relativePath = fileURL.path.replacingOccurrences(of: outputDir.path + "/", with: "")

            let category = AssetClassifier.classify(path: relativePath, engine: .unreal)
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
            engine: .unreal,
            extractedAt: Date(),
            totalAssets: assetEntries.count,
            totalSize: totalSize,
            assets: assetEntries,
            categories: categoriesMap
        )

        try manifest.write(to: outputDir.appendingPathComponent("manifest.json"))

        // Run deep analysis: uasset parsing + material conversion via Python
        // Deep analysis uses the ORIGINAL content dir (not the copy) for speed
        // since copying 1GB+ of .uasset files just to parse headers is wasteful
        progress(0.85, "Analyzing assets...")
        runDeepAnalysis(contentDir: contentDir, outputDir: outputDir)
        if !fm.fileExists(atPath: outputDir.appendingPathComponent("converted/manifest.json").path) {
            let copiedContent = outputDir.appendingPathComponent("Content")
            if fm.fileExists(atPath: copiedContent.path) {
                runDeepAnalysis(contentDir: copiedContent, outputDir: outputDir)
            }
        }

        // Extract textures as PNG via Oodle/zlib decompression
        progress(0.85, "Extracting textures...")
        let texCount = extractTextures(contentDir: contentDir, outputDir: outputDir)

        // Extract static meshes as OBJ+GLB
        progress(0.89, "Extracting static meshes...")
        let meshCount = extractMeshes(contentDir: contentDir, outputDir: outputDir)

        // Extract skeletal meshes as GLB with skeleton
        progress(0.92, "Extracting skeletal meshes...")
        let skelCount = extractSkeletalMeshes(contentDir: contentDir, outputDir: outputDir)

        // Convert material graphs to GLSL
        progress(0.95, "Converting materials to GLSL...")
        let matGLSLCount = extractMaterialGLSL(contentDir: contentDir, outputDir: outputDir)

        // Extract animations
        progress(0.97, "Extracting animations...")
        let animCount = extractAnimations(contentDir: contentDir, outputDir: outputDir)

        var parts: [String] = ["\(assetEntries.count) assets"]
        if texCount > 0 { parts.append("\(texCount) textures") }
        if meshCount > 0 { parts.append("\(meshCount) static meshes") }
        if skelCount > 0 { parts.append("\(skelCount) skeletal meshes") }
        if matGLSLCount > 0 { parts.append("\(matGLSLCount) materials→GLSL") }
        if animCount > 0 { parts.append("\(animCount) animations") }
        progress(1.0, "Done! " + parts.joined(separator: ", ") + ".")
        return manifest
    }

    /// Run uasset_parser.py + unreal_material_converter.py for deep asset analysis
    private func runDeepAnalysis(contentDir: URL, outputDir: URL) {
        let toolsDir = findToolsDir()
        guard let toolsDir else { return }

        let parserScript = toolsDir.appendingPathComponent("uasset_parser.py").path
        let converterScript = toolsDir.appendingPathComponent("unreal_material_converter.py").path

        guard fm.fileExists(atPath: parserScript),
              fm.fileExists(atPath: converterScript) else { return }

        let projectJSON = outputDir.appendingPathComponent("project_analysis.json").path

        let logFile = outputDir.appendingPathComponent("_rverter_log.txt").path

        // Step 1: Parse all uassets → project_analysis.json
        do {
            try Shell.run(
                "/opt/homebrew/bin/python3 \(shellEscape(parserScript)) \(shellEscape(contentDir.path)) > \(shellEscape(projectJSON)) 2>> \(shellEscape(logFile))"
            )
        } catch {
            try? "Step1 error: \(error)\n".write(toFile: logFile, atomically: true, encoding: .utf8)
            return
        }

        guard fm.fileExists(atPath: projectJSON),
              (try? fm.attributesOfItem(atPath: projectJSON)[.size] as? Int) ?? 0 > 10 else {
            try? "Step1: project_analysis.json missing or empty\n".write(toFile: logFile, atomically: true, encoding: .utf8)
            return
        }

        // Step 2: Convert materials to common format
        let materialsDir = outputDir.appendingPathComponent("converted").path
        do {
            try Shell.run(
                "/opt/homebrew/bin/python3 \(shellEscape(converterScript)) \(shellEscape(projectJSON)) \(shellEscape(materialsDir)) 2>> \(shellEscape(logFile))"
            )
        } catch {
            try? "Step2 error: \(error)\n".write(toFile: logFile, atomically: true, encoding: .utf8)
        }
    }

    /// Extract textures from .uasset files via Oodle decompression
    private func extractTextures(contentDir: URL, outputDir: URL) -> Int {
        guard let toolsDir = findToolsDir() else { return 0 }
        let extractorScript = toolsDir.appendingPathComponent("uasset_extractor.py").path
        guard fm.fileExists(atPath: extractorScript) else { return 0 }

        let texturesDir = outputDir.appendingPathComponent("textures").path
        do {
            let output = try Shell.run(
                "/opt/homebrew/bin/python3 \(shellEscape(extractorScript)) extract-textures \(shellEscape(contentDir.path)) \(shellEscape(texturesDir))"
            )
            // Parse "extracted" count from JSON output
            if let range = output.range(of: #""extracted": (\d+)"#, options: .regularExpression),
               let numStr = output[range].split(separator: ":").last?.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)),
               let count = Int(numStr) {
                return count
            }
        } catch { }
        return 0
    }

    /// Extract static meshes as OBJ+GLB via FMeshDescription parsing
    private func extractMeshes(contentDir: URL, outputDir: URL) -> Int {
        guard let toolsDir = findToolsDir() else { return 0 }
        let extractorScript = toolsDir.appendingPathComponent("uasset_extractor.py").path
        guard fm.fileExists(atPath: extractorScript) else { return 0 }

        let meshesDir = outputDir.appendingPathComponent("meshes").path
        do {
            let output = try Shell.run(
                "/opt/homebrew/bin/python3 \(shellEscape(extractorScript)) extract-meshes \(shellEscape(contentDir.path)) \(shellEscape(meshesDir))"
            )
            if let range = output.range(of: #""extracted": (\d+)"#, options: .regularExpression),
               let numStr = output[range].split(separator: ":").last?.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)),
               let count = Int(numStr) {
                return count
            }
        } catch { }
        return 0
    }

    /// Extract skeletal meshes (characters, weapons, vehicles) as GLB with skeleton
    private func extractSkeletalMeshes(contentDir: URL, outputDir: URL) -> Int {
        guard let toolsDir = findToolsDir() else { return 0 }
        let script = toolsDir.appendingPathComponent("skeletal_mesh_extractor.py").path
        guard fm.fileExists(atPath: script) else { return 0 }

        let outDir = outputDir.appendingPathComponent("skeletal_meshes").path
        return runPythonExtractor(
            script: script,
            args: "--batch \(shellEscape(contentDir.path)) \(shellEscape(outDir))"
        )
    }

    /// Convert UE material graphs to GLSL fragment shaders
    private func extractMaterialGLSL(contentDir: URL, outputDir: URL) -> Int {
        guard let toolsDir = findToolsDir() else { return 0 }
        let script = toolsDir.appendingPathComponent("ue_material_to_glsl.py").path
        guard fm.fileExists(atPath: script) else { return 0 }

        let outDir = outputDir.appendingPathComponent("materials_glsl").path
        return runPythonExtractor(
            script: script,
            args: "--batch \(shellEscape(contentDir.path)) \(shellEscape(outDir))"
        )
    }

    /// Extract animations from AnimSequence .uassets
    private func extractAnimations(contentDir: URL, outputDir: URL) -> Int {
        guard let toolsDir = findToolsDir() else { return 0 }
        let script = toolsDir.appendingPathComponent("anim_extractor.py").path
        guard fm.fileExists(atPath: script) else { return 0 }

        let outDir = outputDir.appendingPathComponent("animations").path
        return runPythonExtractor(
            script: script,
            args: "--batch \(shellEscape(contentDir.path)) \(shellEscape(outDir))"
        )
    }

    /// Run a Python extraction script and return the "extracted" count from JSON output
    private func runPythonExtractor(script: String, args: String) -> Int {
        do {
            let output = try Shell.run(
                "/opt/homebrew/bin/python3 \(shellEscape(script)) \(args)"
            )
            if let range = output.range(of: #""extracted": (\d+)"#, options: .regularExpression),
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
            // Inside .app bundle
            Bundle.main.resourcePath.map { $0 + "/tools" },
            // Relative to bundle
            Optional(Bundle.main.bundlePath + "/../tools"),
            Optional(Bundle.main.bundlePath + "/../../tools"),
            // Development: CWD
            Optional(fm.currentDirectoryPath + "/tools"),
            // Fallback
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

    /// Copy directory tree, converting backslash-separated paths to proper directories
    private func copyFixingPaths(
        from source: URL,
        to dest: URL,
        progress: @escaping (Double, String) -> Void
    ) throws {
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)

        let enumerator = fm.enumerator(
            at: source,
            includingPropertiesForKeys: [.isRegularFileKey]
        )

        while let fileURL = enumerator?.nextObject() as? URL {
            guard let resourceValues = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]),
                  resourceValues.isRegularFile == true else { continue }

            // Get path relative to source
            var relativePath = fileURL.path.replacingOccurrences(of: source.path + "/", with: "")

            // Fix backslash paths
            relativePath = relativePath.replacingOccurrences(of: "\\", with: "/")

            let destFile = dest.appendingPathComponent(relativePath)
            let destDir = destFile.deletingLastPathComponent()
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

            if fm.fileExists(atPath: destFile.path) {
                try fm.removeItem(at: destFile)
            }
            try fm.copyItem(at: fileURL, to: destFile)
        }
    }

    private func shellEscape(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
