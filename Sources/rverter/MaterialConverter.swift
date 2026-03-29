import Foundation

// MARK: - Common Material Format (Unity + Unreal agnostic)

struct CommonMaterial: Codable {
    var version = "1.0"
    let name: String
    let source: MaterialSource
    let pbr: PBRProperties
    let extended: ExtendedProperties
    let rawProperties: RawProperties

    struct MaterialSource: Codable {
        let engine: String                // "unity" | "unreal"
        let shader: String                // shader name
        let shaderFile: String?           // path to .shader if custom
        let renderPipeline: String        // "builtin" | "URP" | "HDRP" | "UE5"
        let conversionConfidence: Double  // 0.0 - 1.0
        let hasCustomShader: Bool
    }

    struct PBRProperties: Codable {
        let baseColor: [Double]           // RGBA
        let baseColorTexture: String?
        let metallic: Double
        let roughness: Double
        let metallicRoughnessTexture: String?
        let normalTexture: String?
        let normalScale: Double
        let occlusionTexture: String?
        let occlusionStrength: Double
        let emissiveColor: [Double]       // RGB
        let emissiveTexture: String?
        let alphaMode: String             // "OPAQUE" | "MASK" | "BLEND"
        let alphaCutoff: Double
        let doubleSided: Bool
    }

    struct ExtendedProperties: Codable {
        let toon: ToonProperties?
        let vertexAnimation: VertexAnimProperties?
        let specialEffect: SpecialEffectProperties?
        let subsurface: SubsurfaceProperties?
        let clearCoat: ClearCoatProperties?
    }

    struct ToonProperties: Codable {
        let rampTexture: String?
        let outlineWidth: Double?
        let outlineColor: [Double]?
        let colors: [[Double]]?
        let colorLevels: [Double]?
    }

    struct VertexAnimProperties: Codable {
        let type: String?               // "wind" | "wave"
        let windScroll: Double?
        let windJitter: Double?
        let windNoiseTexture: String?
        let waveAmplitude: Double?
        let waveSpeed: Double?
    }

    struct SpecialEffectProperties: Codable {
        let type: String?               // "water" | "fire" | "hologram" | "shield"
        let properties: [String: Double]?
        let colors: [String: [Double]]?
        let textures: [String: String]?
    }

    struct SubsurfaceProperties: Codable {
        let mask: Double?
        let thickness: Double?
        let transmittanceColor: [Double]?
    }

    struct ClearCoatProperties: Codable {
        let mask: Double?
        let smoothness: Double?
    }

    struct RawProperties: Codable {
        let floats: [String: Double]
        let colors: [String: [Double]]
        let textures: [String: String]   // property -> resolved path or "guid:xxx"
    }
}

// MARK: - Unity Material Converter

struct UnityMaterialConverter {
    let fm = FileManager.default

    // Well-known Unity built-in shader fileIDs
    private let builtinShaders: [String: String] = [
        "46": "Standard",
        "45": "Standard (Specular setup)",
        "10703": "Unlit/Texture",
        "10720": "Unlit/Color",
        "10752": "Unlit/Transparent",
        "106": "Skybox/Procedural",
        "10750": "Particles/Standard Unlit",
        "10770": "Sprites/Default",
    ]

    // Known HDRP/URP Lit shader GUIDs
    private let knownPipelineShaders: [String: (name: String, pipeline: String)] = [
        "6e4ae4064600d784cac1e41a9e6f2e59": ("HDRP/Lit", "HDRP"),
        "933532a4fcc9baf4fa0491de14d08ed7": ("Universal Render Pipeline/Lit", "URP"),
        "650dd9526735d5b46b76ea6a36571c6b": ("Universal Render Pipeline/Simple Lit", "URP"),
        "0406db5a14f94604a8c57ccfbc9f3b46": ("Universal Render Pipeline/Unlit", "URP"),
    ]

    /// Convert a Unity .mat YAML to common material format
    func convert(
        matYAML: String,
        matName: String,
        guidToPath: [String: String],
        shaderSources: [String: String]   // guid -> shader source code
    ) -> CommonMaterial {
        // Detect shader
        let (shaderName, pipeline, isCustom, shaderGUID) = detectShader(matYAML)

        // Extract raw properties
        let raw = extractRawProperties(matYAML: matYAML, guidToPath: guidToPath)

        // Map to PBR
        let pbr = mapToPBR(raw: raw, shaderName: shaderName, pipeline: pipeline)

        // Detect extended properties
        let extended = detectExtended(raw: raw, shaderName: shaderName)

        // Calculate conversion confidence
        let confidence = calculateConfidence(shaderName: shaderName, pipeline: pipeline, isCustom: isCustom)

        // Get shader file path if custom
        let shaderFile: String?
        if isCustom, let guid = shaderGUID {
            shaderFile = guidToPath[guid]
        } else {
            shaderFile = nil
        }

        let source = CommonMaterial.MaterialSource(
            engine: "unity",
            shader: shaderName,
            shaderFile: shaderFile,
            renderPipeline: pipeline,
            conversionConfidence: confidence,
            hasCustomShader: isCustom
        )

        return CommonMaterial(
            name: matName,
            source: source,
            pbr: pbr,
            extended: extended,
            rawProperties: raw
        )
    }

    // MARK: - Shader Detection

    private func detectShader(_ matYAML: String) -> (name: String, pipeline: String, isCustom: Bool, guid: String?) {
        let refPattern = #"m_Shader:\s*\{fileID:\s*(-?\d+)(?:,\s*guid:\s*([0-9a-f]+))?"#
        guard let regex = try? NSRegularExpression(pattern: refPattern),
              let match = regex.firstMatch(in: matYAML, range: NSRange(matYAML.startIndex..., in: matYAML)) else {
            return ("Unknown", "unknown", true, nil)
        }

        let fileID = Range(match.range(at: 1), in: matYAML).map { String(matYAML[$0]) } ?? "0"
        let guid = Range(match.range(at: 2), in: matYAML).map { String(matYAML[$0]) }

        // Check built-in by GUID pattern
        if guid == "0000000000000000f000000000000000" || guid == nil {
            if let name = builtinShaders[fileID] {
                return (name, "builtin", false, nil)
            }
            return ("Standard", "builtin", false, nil)
        }

        // Check known pipeline shaders
        if let guid, let known = knownPipelineShaders[guid] {
            return (known.name, known.pipeline, false, guid)
        }

        // Custom shader
        let shaderName = extractShaderName(matYAML) ?? "Custom"
        return (shaderName, "custom", true, guid)
    }

    private func extractShaderName(_ matYAML: String) -> String? {
        // Try to get shader name from keywords or tags
        let keywords = extractString(key: "m_ShaderKeywords", from: matYAML)
        if let kw = keywords, kw.contains("_NORMALMAP_TANGENT_SPACE") {
            return "Pipeline/Lit (detected from keywords)"
        }
        return nil
    }

    // MARK: - Raw Property Extraction

    private func extractRawProperties(matYAML: String, guidToPath: [String: String]) -> CommonMaterial.RawProperties {
        var floats: [String: Double] = [:]
        var colors: [String: [Double]] = [:]
        var textures: [String: String] = [:]

        // Parse floats section
        let floatRegex = try! NSRegularExpression(pattern: #"- (\w+):\s+([\d.eE+-]+)"#)
        if let section = extractYAMLSection(key: "m_Floats", from: matYAML) {
            let range = NSRange(section.startIndex..., in: section)
            for match in floatRegex.matches(in: section, range: range) {
                if let nR = Range(match.range(at: 1), in: section),
                   let vR = Range(match.range(at: 2), in: section),
                   let val = Double(section[vR]) {
                    floats[String(section[nR])] = val
                }
            }
        }

        // Parse Ints as floats
        if let section = extractYAMLSection(key: "m_Ints", from: matYAML) {
            let range = NSRange(section.startIndex..., in: section)
            for match in floatRegex.matches(in: section, range: range) {
                if let nR = Range(match.range(at: 1), in: section),
                   let vR = Range(match.range(at: 2), in: section),
                   let val = Double(section[vR]) {
                    floats[String(section[nR])] = val
                }
            }
        }

        // Parse colors
        let colorRegex = try! NSRegularExpression(
            pattern: #"- (\w+):\s+\{r:\s*([\d.eE+-]+),\s*g:\s*([\d.eE+-]+),\s*b:\s*([\d.eE+-]+),\s*a:\s*([\d.eE+-]+)\}"#
        )
        if let section = extractYAMLSection(key: "m_Colors", from: matYAML) {
            let range = NSRange(section.startIndex..., in: section)
            for match in colorRegex.matches(in: section, range: range) {
                if let nR = Range(match.range(at: 1), in: section),
                   let rR = Range(match.range(at: 2), in: section),
                   let gR = Range(match.range(at: 3), in: section),
                   let bR = Range(match.range(at: 4), in: section),
                   let aR = Range(match.range(at: 5), in: section) {
                    colors[String(section[nR])] = [
                        Double(section[rR]) ?? 0, Double(section[gR]) ?? 0,
                        Double(section[bR]) ?? 0, Double(section[aR]) ?? 0
                    ]
                }
            }
        }

        // Parse textures
        let texRegex = try! NSRegularExpression(
            pattern: #"- (\w+):\s*\n\s+m_Texture:\s+\{fileID:\s*(-?\d+)(?:,\s*guid:\s*([0-9a-f]+))?"#
        )
        let fullRange = NSRange(matYAML.startIndex..., in: matYAML)
        for match in texRegex.matches(in: matYAML, range: fullRange) {
            if let nR = Range(match.range(at: 1), in: matYAML) {
                let name = String(matYAML[nR])
                let fid = Range(match.range(at: 2), in: matYAML).map { String(matYAML[$0]) } ?? "0"
                let guid = Range(match.range(at: 3), in: matYAML).map { String(matYAML[$0]) }

                if fid != "0", let guid {
                    textures[name] = guidToPath[guid] ?? "guid:\(guid)"
                }
            }
        }

        return CommonMaterial.RawProperties(floats: floats, colors: colors, textures: textures)
    }

    // MARK: - PBR Mapping

    private func mapToPBR(raw: CommonMaterial.RawProperties, shaderName: String, pipeline: String) -> CommonMaterial.PBRProperties {
        // Base color
        let baseColor = raw.colors["_Color"] ?? raw.colors["_BaseColor"] ?? [1, 1, 1, 1]
        let baseColorTex = raw.textures["_MainTex"] ?? raw.textures["_BaseMap"] ?? raw.textures["_BaseColorMap"]

        // Metallic/Roughness
        let metallic = raw.floats["_Metallic"] ?? 0.0
        let smoothness = raw.floats["_Glossiness"] ?? raw.floats["_Smoothness"] ?? 0.5
        let roughness = 1.0 - smoothness
        let mrTex = raw.textures["_MetallicGlossMap"] ?? raw.textures["_MaskMap"]

        // Normal
        let normalTex = raw.textures["_BumpMap"] ?? raw.textures["_NormalMap"]
        let normalScale = raw.floats["_BumpScale"] ?? raw.floats["_NormalScale"] ?? 1.0

        // Occlusion
        let aoTex = raw.textures["_OcclusionMap"]
        let aoStrength = raw.floats["_OcclusionStrength"] ?? 1.0

        // Emission
        let emissionColor = raw.colors["_EmissionColor"] ?? raw.colors["_EmissiveColor"] ?? [0, 0, 0, 1]
        let emissionTex = raw.textures["_EmissionMap"] ?? raw.textures["_EmissiveColorMap"]

        // Alpha mode
        let mode = Int(raw.floats["_Mode"] ?? raw.floats["_Surface"] ?? 0)
        let alphaMode: String
        switch mode {
        case 1: alphaMode = "MASK"
        case 2, 3: alphaMode = "BLEND"
        default: alphaMode = "OPAQUE"
        }
        let alphaCutoff = raw.floats["_Cutoff"] ?? raw.floats["_AlphaCutoff"] ?? 0.5

        let doubleSided = (raw.floats["_Cull"] ?? raw.floats["_CullMode"] ?? 2) == 0
            || (raw.floats["_DoubleSidedEnable"] ?? 0) == 1

        return CommonMaterial.PBRProperties(
            baseColor: baseColor,
            baseColorTexture: baseColorTex,
            metallic: metallic,
            roughness: roughness,
            metallicRoughnessTexture: mrTex,
            normalTexture: normalTex,
            normalScale: normalScale,
            occlusionTexture: aoTex,
            occlusionStrength: aoStrength,
            emissiveColor: Array(emissionColor.prefix(3)),
            emissiveTexture: emissionTex,
            alphaMode: alphaMode,
            alphaCutoff: alphaCutoff,
            doubleSided: doubleSided
        )
    }

    // MARK: - Extended Properties Detection

    private func detectExtended(raw: CommonMaterial.RawProperties, shaderName: String) -> CommonMaterial.ExtendedProperties {
        var toon: CommonMaterial.ToonProperties?
        var vertAnim: CommonMaterial.VertexAnimProperties?
        var special: CommonMaterial.SpecialEffectProperties?
        var subsurface: CommonMaterial.SubsurfaceProperties?
        var clearCoat: CommonMaterial.ClearCoatProperties?

        let name = shaderName.lowercased()

        // Toon detection
        if name.contains("toon") || raw.textures["_TextureRamp"] != nil {
            toon = CommonMaterial.ToonProperties(
                rampTexture: raw.textures["_TextureRamp"],
                outlineWidth: raw.floats["_OutlineWidth"],
                outlineColor: raw.colors["_OutlineColor"],
                colors: [raw.colors["_Color1"], raw.colors["_Color2"]].compactMap { $0 },
                colorLevels: [raw.floats["_Color1Level"]].compactMap { $0 }
            )
        }

        // Wind/wave detection
        if raw.floats["_WindScroll"] != nil || raw.floats["_WindForce"] != nil {
            vertAnim = CommonMaterial.VertexAnimProperties(
                type: "wind",
                windScroll: raw.floats["_WindScroll"],
                windJitter: raw.floats["_WindJitter"],
                windNoiseTexture: raw.textures["_WindNoiseTexture"],
                waveAmplitude: nil, waveSpeed: nil
            )
        } else if raw.floats["_WaveAmplitude"] != nil {
            vertAnim = CommonMaterial.VertexAnimProperties(
                type: "wave",
                windScroll: nil, windJitter: nil, windNoiseTexture: nil,
                waveAmplitude: raw.floats["_WaveAmplitude"],
                waveSpeed: raw.floats["_WaveSpeed"]
            )
        }

        // Water/fire detection
        if name.contains("water") || raw.colors["_ShallowColor"] != nil {
            var props: [String: Double] = [:]
            var cols: [String: [Double]] = [:]
            for (k, v) in raw.floats where !k.hasPrefix("_") == false { props[k] = v }
            for (k, v) in raw.colors { cols[k] = v }
            special = CommonMaterial.SpecialEffectProperties(
                type: "water", properties: props, colors: cols, textures: raw.textures
            )
        } else if name.contains("fire") {
            special = CommonMaterial.SpecialEffectProperties(
                type: "fire",
                properties: raw.floats,
                colors: raw.colors,
                textures: raw.textures
            )
        }

        // Subsurface (HDRP)
        if raw.floats["_SubsurfaceMask"] != nil {
            subsurface = CommonMaterial.SubsurfaceProperties(
                mask: raw.floats["_SubsurfaceMask"],
                thickness: raw.floats["_Thickness"],
                transmittanceColor: raw.colors["_TransmittanceColor"]
            )
        }

        // Clear coat
        if raw.floats["_CoatMask"] != nil && (raw.floats["_CoatMask"] ?? 0) > 0 {
            clearCoat = CommonMaterial.ClearCoatProperties(
                mask: raw.floats["_CoatMask"],
                smoothness: raw.floats["_ClearCoatSmoothness"]
            )
        }

        return CommonMaterial.ExtendedProperties(
            toon: toon, vertexAnimation: vertAnim, specialEffect: special,
            subsurface: subsurface, clearCoat: clearCoat
        )
    }

    // MARK: - Confidence Score

    private func calculateConfidence(shaderName: String, pipeline: String, isCustom: Bool) -> Double {
        if !isCustom {
            switch pipeline {
            case "builtin": return shaderName.contains("Standard") ? 0.95 : 0.7
            case "URP", "HDRP": return shaderName.contains("Lit") ? 0.92 : 0.6
            default: return 0.5
            }
        }

        let name = shaderName.lowercased()
        if name.contains("standard") || name.contains("pbr") || name.contains("lit") { return 0.8 }
        if name.contains("unlit") { return 0.85 }
        if name.contains("toon") { return 0.3 }
        if name.contains("water") || name.contains("fire") { return 0.15 }
        if name.contains("particle") || name.contains("hologram") || name.contains("shield") { return 0.1 }
        return 0.4
    }

    // MARK: - Helpers

    private func extractString(key: String, from content: String) -> String? {
        let pattern = key + #":\s*(.+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
              let r = Range(match.range(at: 1), in: content) else { return nil }
        return String(content[r]).trimmingCharacters(in: .whitespaces)
    }

    private func extractYAMLSection(key: String, from yaml: String) -> String? {
        guard let keyRange = yaml.range(of: key + ":") else { return nil }
        let after = String(yaml[keyRange.upperBound...])
        let lines = after.components(separatedBy: .newlines)

        var section: [String] = []
        var started = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("m_") {
                if trimmed.hasPrefix("- ") { started = true }
                if started && !trimmed.hasPrefix("- ") && !trimmed.hasPrefix("m_Texture") &&
                   !trimmed.hasPrefix("m_Scale") && !trimmed.hasPrefix("m_Offset") {
                    break
                }
                section.append(line)
            } else if started {
                break
            }
        }
        return section.isEmpty ? nil : section.joined(separator: "\n")
    }
}
