import Foundation

// MARK: - Prefab → glTF Conversion Pipeline

struct PrefabConverter {
    let fm = FileManager.default
    let prefabParser = PrefabParser()
    let materialConverter = UnityMaterialConverter()
    let shaderGenerator = GLSLGenerator()

    struct ConversionResult {
        let prefabName: String
        let outputDir: URL
        let glbPath: URL?
        let materialCount: Int
        let meshCount: Int
        let customShaderCount: Int
        let confidence: Double       // average conversion confidence
        let warnings: [String]
    }

    /// Convert a Unity prefab and all its dependencies to glTF + sidecars
    func convert(
        prefabPath: String,
        prefabYAML: String,
        extractedDir: URL,         // root of extracted .unitypackage
        guidToPath: [String: String],
        outputDir: URL,
        progress: @escaping (Double, String) -> Void
    ) throws -> ConversionResult {
        let prefabName = (prefabPath as NSString).deletingPathExtension
            .components(separatedBy: "/").last ?? "Unnamed"

        let outDir = outputDir.appendingPathComponent(prefabName)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        var warnings: [String] = []

        // 1. Parse prefab
        progress(0.05, "Parsing prefab \(prefabName)...")
        let prefab = prefabParser.parse(yaml: prefabYAML)

        // 2. Collect all dependencies
        progress(0.1, "Resolving dependencies...")
        let deps = collectDependencies(prefab: prefab, guidToPath: guidToPath, extractedDir: extractedDir)

        // 3. Convert meshes (FBX → glTF via assimp)
        progress(0.2, "Converting meshes...")
        let meshDir = outDir.appendingPathComponent("meshes")
        try fm.createDirectory(at: meshDir, withIntermediateDirectories: true)
        var meshPaths: [String: URL] = [:]

        for (guid, fbxPath) in deps.meshes {
            let srcURL = extractedDir.appendingPathComponent(fbxPath)
            let fbxName = (fbxPath as NSString).lastPathComponent
            let baseName = (fbxName as NSString).deletingPathExtension

            if fm.fileExists(atPath: srcURL.path) {
                let destFBX = meshDir.appendingPathComponent(fbxName)
                if !fm.fileExists(atPath: destFBX.path) {
                    try fm.copyItem(at: srcURL, to: destFBX)
                }

                // Convert FBX → glTF via assimp
                let glbDest = meshDir.appendingPathComponent("\(baseName).glb")
                do {
                    try Shell.run(
                        "assimp export \(shellEscape(destFBX.path)) \(shellEscape(glbDest.path)) -f glb2"
                    )
                    meshPaths[guid] = glbDest
                } catch {
                    // Keep FBX if assimp fails
                    meshPaths[guid] = destFBX
                    warnings.append("assimp failed for \(fbxName): \(error.localizedDescription)")
                }
            }
        }

        // 4. Copy and convert textures
        progress(0.4, "Processing textures...")
        let texDir = outDir.appendingPathComponent("textures")
        try fm.createDirectory(at: texDir, withIntermediateDirectories: true)

        for (_, texPath) in deps.textures {
            let srcURL = extractedDir.appendingPathComponent(texPath)
            let texName = (texPath as NSString).lastPathComponent
            if fm.fileExists(atPath: srcURL.path) {
                let destTex = texDir.appendingPathComponent(texName)
                if !fm.fileExists(atPath: destTex.path) {
                    try fm.copyItem(at: srcURL, to: destTex)
                }
            }
        }

        // 5. Convert materials
        progress(0.55, "Converting materials...")
        let matDir = outDir.appendingPathComponent("materials")
        try fm.createDirectory(at: matDir, withIntermediateDirectories: true)
        var confidences: [Double] = []

        for (_, matInfo) in deps.materials {
            let matOutDir = matDir.appendingPathComponent(matInfo.name)
            try fm.createDirectory(at: matOutDir, withIntermediateDirectories: true)

            let common = materialConverter.convert(
                matYAML: matInfo.yaml,
                matName: matInfo.name,
                guidToPath: guidToPath,
                shaderSources: deps.shaderSources
            )
            confidences.append(common.source.conversionConfidence)

            // Write material.json
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let matData = try encoder.encode(common)
            try matData.write(to: matOutDir.appendingPathComponent("material.json"))

            // If custom shader, transpile to GLSL
            if common.source.hasCustomShader,
               let shaderGUID = extractShaderGUID(from: matInfo.yaml),
               let shaderSource = deps.shaderSources[shaderGUID] {
                let shaderDir = matOutDir.appendingPathComponent("shader")
                try fm.createDirectory(at: shaderDir, withIntermediateDirectories: true)

                let glslOutput = shaderGenerator.convert(shaderSource: shaderSource)
                try glslOutput.vertexShader.write(
                    to: shaderDir.appendingPathComponent("vertex.glsl"),
                    atomically: true, encoding: .utf8
                )
                try glslOutput.fragmentShader.write(
                    to: shaderDir.appendingPathComponent("fragment.glsl"),
                    atomically: true, encoding: .utf8
                )
                try glslOutput.originalSource.write(
                    to: shaderDir.appendingPathComponent("original.shader"),
                    atomically: true, encoding: .utf8
                )

                let paramsData = try encoder.encode(glslOutput.params)
                try paramsData.write(to: shaderDir.appendingPathComponent("params.json"))
            }

            // Copy referenced textures into material dir
            for (_, texRef) in common.rawProperties.textures {
                if texRef.hasPrefix("guid:") { continue }
                let texSrc = extractedDir.appendingPathComponent(texRef)
                if fm.fileExists(atPath: texSrc.path) {
                    let texName = (texRef as NSString).lastPathComponent
                    let texDest = matOutDir.appendingPathComponent(texName)
                    if !fm.fileExists(atPath: texDest.path) {
                        try? fm.copyItem(at: texSrc, to: texDest)
                    }
                }
            }
        }

        // 6. Write scene graph (prefab.json)
        progress(0.75, "Writing scene data...")
        let extrasDir = outDir.appendingPathComponent("extras")
        try fm.createDirectory(at: extrasDir, withIntermediateDirectories: true)

        let sceneData = buildSceneJSON(prefab: prefab, guidToPath: guidToPath, deps: deps)
        try sceneData.write(to: extrasDir.appendingPathComponent("prefab.json"))

        // Write physics data
        if !prefab.colliders.isEmpty {
            let physicsData = buildPhysicsJSON(prefab: prefab)
            try physicsData.write(to: extrasDir.appendingPathComponent("physics.json"))
        }

        // Write animator data
        for (_, anim) in prefab.animators {
            if let ctrlGUID = anim.controller.guid, let ctrlPath = guidToPath[ctrlGUID] {
                let ctrlSrc = extractedDir.appendingPathComponent(ctrlPath)
                if fm.fileExists(atPath: ctrlSrc.path) {
                    let animDir = extrasDir.appendingPathComponent("animations")
                    try fm.createDirectory(at: animDir, withIntermediateDirectories: true)
                    let dest = animDir.appendingPathComponent("controller.yaml")
                    try? fm.copyItem(at: ctrlSrc, to: dest)
                }
            }
        }

        // 7. Build combined glTF if we have meshes
        progress(0.85, "Assembling output...")
        var primaryGLB: URL?
        if let firstMeshGUID = deps.meshes.keys.first,
           let meshURL = meshPaths[firstMeshGUID] {
            primaryGLB = meshURL
            // Copy/link as the primary output
            let mainGLB = outDir.appendingPathComponent("\(prefabName).glb")
            if !fm.fileExists(atPath: mainGLB.path) {
                try? fm.copyItem(at: meshURL, to: mainGLB)
            }
            primaryGLB = mainGLB
        }

        // 8. Write conversion manifest
        progress(0.95, "Writing manifest...")
        let avgConfidence = confidences.isEmpty ? 1.0 : confidences.reduce(0, +) / Double(confidences.count)
        let customShaderCount = deps.materials.values.filter { mat in
            let yaml = mat.yaml
            let ref = extractShaderRef(from: yaml)
            return ref?.guid != nil && ref?.guid != "0000000000000000f000000000000000"
        }.count

        let manifest: [String: Any] = [
            "prefab": prefabName,
            "meshCount": deps.meshes.count,
            "materialCount": deps.materials.count,
            "textureCount": deps.textures.count,
            "customShaderCount": customShaderCount,
            "averageConfidence": avgConfidence,
            "warnings": warnings,
            "gameObjects": prefab.gameObjects.count,
            "bones": prefab.transforms.values.filter({ t in
                let go = prefab.gameObjects[t.gameObjectID]
                return go?.components.count == 1 // transform-only = bone
            }).count,
        ]
        let manifestData = try JSONSerialization.data(
            withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]
        )
        try manifestData.write(to: outDir.appendingPathComponent("manifest.json"))

        progress(1.0, "Done! \(prefabName)")

        return ConversionResult(
            prefabName: prefabName,
            outputDir: outDir,
            glbPath: primaryGLB,
            materialCount: deps.materials.count,
            meshCount: deps.meshes.count,
            customShaderCount: customShaderCount,
            confidence: avgConfidence,
            warnings: warnings
        )
    }

    // MARK: - Dependency Collection

    struct Dependencies {
        var meshes: [String: String] = [:]        // guid -> path
        var materials: [String: (name: String, yaml: String)] = [:]  // guid -> (name, yaml content)
        var textures: [String: String] = [:]       // guid -> path
        var shaderSources: [String: String] = [:]  // guid -> shader source
        var animations: [String: String] = [:]     // guid -> path
        var controllers: [String: String] = [:]    // guid -> path
    }

    private func collectDependencies(
        prefab: ParsedPrefab,
        guidToPath: [String: String],
        extractedDir: URL
    ) -> Dependencies {
        var deps = Dependencies()

        // Collect mesh references
        for mf in prefab.meshFilters.values {
            if let guid = mf.mesh.guid, let path = guidToPath[guid] {
                deps.meshes[guid] = path
            }
        }
        for sr in prefab.skinnedRenderers.values {
            if let guid = sr.mesh.guid, let path = guidToPath[guid] {
                deps.meshes[guid] = path
            }
        }

        // Collect material references and load their YAML
        var materialGUIDs = Set<String>()
        for mr in prefab.meshRenderers.values {
            for matRef in mr.materials {
                if let guid = matRef.guid { materialGUIDs.insert(guid) }
            }
        }
        for sr in prefab.skinnedRenderers.values {
            for matRef in sr.materials {
                if let guid = matRef.guid { materialGUIDs.insert(guid) }
            }
        }

        for guid in materialGUIDs {
            guard let path = guidToPath[guid] else { continue }
            let matURL = extractedDir.appendingPathComponent(path)
            guard let yaml = try? String(contentsOf: matURL, encoding: .utf8) else { continue }
            let name = (path as NSString).lastPathComponent
                .replacingOccurrences(of: ".mat", with: "")
            deps.materials[guid] = (name: name, yaml: yaml)

            // Collect textures referenced by this material
            let texGUIDs = extractTextureGUIDs(from: yaml)
            for texGUID in texGUIDs {
                if let texPath = guidToPath[texGUID] {
                    deps.textures[texGUID] = texPath
                }
            }

            // Collect shader if custom
            if let shaderGUID = extractShaderGUID(from: yaml),
               let shaderPath = guidToPath[shaderGUID] {
                let shaderURL = extractedDir.appendingPathComponent(shaderPath)
                if let src = try? String(contentsOf: shaderURL, encoding: .utf8) {
                    deps.shaderSources[shaderGUID] = src
                }
            }
        }

        // Collect animator controllers
        for anim in prefab.animators.values {
            if let guid = anim.controller.guid, let path = guidToPath[guid] {
                deps.controllers[guid] = path
            }
        }

        return deps
    }

    // MARK: - Scene Graph JSON

    private func buildSceneJSON(prefab: ParsedPrefab, guidToPath: [String: String], deps: Dependencies) -> Data {
        var nodes: [[String: Any]] = []

        func buildNode(transformID: String) -> [String: Any]? {
            guard let transform = prefab.transforms[transformID] else { return nil }
            let go = prefab.gameObjects[transform.gameObjectID]

            var node: [String: Any] = [
                "name": go?.name ?? "Node",
                "translation": [transform.localPosition.x, transform.localPosition.y, transform.localPosition.z],
                "rotation": [transform.localRotation.x, transform.localRotation.y,
                            transform.localRotation.z, transform.localRotation.w],
                "scale": [transform.localScale.x, transform.localScale.y, transform.localScale.z],
            ]

            // Mesh reference
            if let goID = go?.fileID {
                if let mf = prefab.meshFilters.values.first(where: { $0.gameObjectID == goID }),
                   let meshGUID = mf.mesh.guid {
                    node["mesh"] = guidToPath[meshGUID] ?? "guid:\(meshGUID)"
                }
                if let mr = prefab.meshRenderers.values.first(where: { $0.gameObjectID == goID }) {
                    node["materials"] = mr.materials.compactMap { ref in
                        ref.guid.flatMap { deps.materials[$0]?.name ?? "guid:\($0)" }
                    }
                }
                if let sr = prefab.skinnedRenderers.values.first(where: { $0.gameObjectID == goID }) {
                    node["skinnedMesh"] = sr.mesh.guid.flatMap { guidToPath[$0] } ?? "null"
                    node["materials"] = sr.materials.compactMap { ref in
                        ref.guid.flatMap { deps.materials[$0]?.name ?? "guid:\($0)" }
                    }
                    node["boneCount"] = sr.bones.count
                }
            }

            // Recurse children
            var children: [[String: Any]] = []
            for childID in transform.children {
                if let childNode = buildNode(transformID: childID) {
                    children.append(childNode)
                }
            }
            if !children.isEmpty {
                node["children"] = children
            }

            return node
        }

        for root in prefab.rootTransforms {
            if let node = buildNode(transformID: root.fileID) {
                nodes.append(node)
            }
        }

        let scene: [String: Any] = [
            "version": "1.0",
            "generator": "rverter",
            "nodes": nodes,
            "meshes": deps.meshes.mapValues { $0 },
            "materials": deps.materials.mapValues { $0.name },
        ]

        return (try? JSONSerialization.data(withJSONObject: scene, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    // MARK: - Physics JSON

    private func buildPhysicsJSON(prefab: ParsedPrefab) -> Data {
        var colliders: [[String: Any]] = []
        for (_, col) in prefab.colliders {
            var entry: [String: Any] = [
                "type": col.colliderType,
                "isTrigger": col.isTrigger,
                "gameObject": prefab.gameObjects[col.gameObjectID]?.name ?? col.gameObjectID,
            ]
            if let c = col.center { entry["center"] = [c.x, c.y, c.z] }
            if let s = col.size { entry["size"] = [s.x, s.y, s.z] }
            if let r = col.radius { entry["radius"] = r }
            if let h = col.height { entry["height"] = h }
            colliders.append(entry)
        }

        let data: [String: Any] = ["colliders": colliders]
        return (try? JSONSerialization.data(withJSONObject: data, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    // MARK: - Helpers

    private func extractTextureGUIDs(from matYAML: String) -> [String] {
        // Match non-null texture refs (fileID != 0 when guid present)
        let regex = try! NSRegularExpression(
            pattern: #"m_Texture:\s*\{fileID:\s*(?!0,)-?\d+,\s*guid:\s*([0-9a-f]+)"#
        )
        let range = NSRange(matYAML.startIndex..., in: matYAML)
        return regex.matches(in: matYAML, range: range).compactMap {
            Range($0.range(at: 1), in: matYAML).map { String(matYAML[$0]) }
        }
    }

    private func extractShaderGUID(from matYAML: String) -> String? {
        let regex = try! NSRegularExpression(
            pattern: #"m_Shader:\s*\{fileID:\s*-?\d+,\s*guid:\s*([0-9a-f]+)"#
        )
        let range = NSRange(matYAML.startIndex..., in: matYAML)
        guard let match = regex.firstMatch(in: matYAML, range: range),
              let r = Range(match.range(at: 1), in: matYAML) else { return nil }
        let guid = String(matYAML[r])
        return guid == "0000000000000000f000000000000000" ? nil : guid
    }

    private func extractShaderRef(from matYAML: String) -> UnityRef? {
        let regex = try! NSRegularExpression(
            pattern: #"m_Shader:\s*\{fileID:\s*(-?\d+)(?:,\s*guid:\s*([0-9a-f]+))?"#
        )
        let range = NSRange(matYAML.startIndex..., in: matYAML)
        guard let match = regex.firstMatch(in: matYAML, range: range) else { return nil }
        let fid = Range(match.range(at: 1), in: matYAML).map { String(matYAML[$0]) } ?? "0"
        let guid = Range(match.range(at: 2), in: matYAML).map { String(matYAML[$0]) }
        return UnityRef(fileID: fid, guid: guid, type: nil)
    }

    private func shellEscape(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
