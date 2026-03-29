import Foundation

// MARK: - Unity YAML Document Types (ClassIDs)

enum UnityClassID: Int {
    case gameObject = 1
    case transform = 4
    case meshRenderer = 23
    case meshFilter = 33
    case meshCollider = 64
    case animator = 95
    case animation = 111
    case skinnedMeshRenderer = 137
    case monoBehaviour = 114
    case boxCollider = 65
    case sphereCollider = 135
    case capsuleCollider = 136
    case rigidbody = 54
    case light = 108
    case camera = 20
    case audioSource = 82
    case particleSystem = 198
    case lodGroup = 205
    case unknown = -1
}

// MARK: - Parsed Prefab Structures

struct UnityRef: Equatable {
    let fileID: String
    let guid: String?
    let type: Int?

    var isNull: Bool { fileID == "0" && guid == nil }
    var isExternal: Bool { guid != nil }

    static let null = UnityRef(fileID: "0", guid: nil, type: nil)
}

struct PrefabGameObject {
    let fileID: String
    let name: String
    let components: [String]  // component fileIDs
    let isActive: Bool
    let layer: Int
    let tag: String
}

struct PrefabTransform {
    let fileID: String
    let gameObjectID: String
    let localPosition: (x: Double, y: Double, z: Double)
    let localRotation: (x: Double, y: Double, z: Double, w: Double)
    let localScale: (x: Double, y: Double, z: Double)
    let children: [String]    // child transform fileIDs
    let parent: String?       // parent transform fileID (nil = root)
}

struct PrefabMeshFilter {
    let fileID: String
    let gameObjectID: String
    let mesh: UnityRef        // reference to FBX submesh
}

struct PrefabMeshRenderer {
    let fileID: String
    let gameObjectID: String
    let materials: [UnityRef] // material references
    let castShadows: Bool
    let receiveShadows: Bool
}

struct PrefabSkinnedMeshRenderer {
    let fileID: String
    let gameObjectID: String
    let materials: [UnityRef]
    let mesh: UnityRef
    let rootBone: String?
    let bones: [String]
    let blendShapeWeights: [Double]
}

struct PrefabAnimator {
    let fileID: String
    let gameObjectID: String
    let controller: UnityRef
    let avatar: UnityRef
}

struct PrefabCollider {
    let fileID: String
    let gameObjectID: String
    let colliderType: String  // "mesh", "box", "sphere", "capsule"
    let isTrigger: Bool
    let mesh: UnityRef?       // for mesh colliders
    let center: (x: Double, y: Double, z: Double)?
    let size: (x: Double, y: Double, z: Double)?   // box
    let radius: Double?       // sphere/capsule
    let height: Double?       // capsule
}

// MARK: - Parsed Prefab

struct ParsedPrefab {
    let gameObjects: [String: PrefabGameObject]
    let transforms: [String: PrefabTransform]
    let meshFilters: [String: PrefabMeshFilter]
    let meshRenderers: [String: PrefabMeshRenderer]
    let skinnedRenderers: [String: PrefabSkinnedMeshRenderer]
    let animators: [String: PrefabAnimator]
    let colliders: [String: PrefabCollider]
    let rawDocuments: [String: String]  // fileID -> raw YAML

    /// Find root transform(s) — transforms with no parent
    var rootTransforms: [PrefabTransform] {
        transforms.values.filter { $0.parent == nil || $0.parent == "0" }
    }

    /// Get the transform for a given gameObject fileID
    func transform(forGameObject goID: String) -> PrefabTransform? {
        transforms.values.first { $0.gameObjectID == goID }
    }

    /// Get all external GUID references (materials, meshes, controllers, etc.)
    var externalRefs: [UnityRef] {
        var refs: [UnityRef] = []
        for mf in meshFilters.values where mf.mesh.isExternal { refs.append(mf.mesh) }
        for mr in meshRenderers.values { refs += mr.materials.filter(\.isExternal) }
        for sr in skinnedRenderers.values {
            refs += sr.materials.filter(\.isExternal)
            if sr.mesh.isExternal { refs.append(sr.mesh) }
        }
        for a in animators.values {
            if a.controller.isExternal { refs.append(a.controller) }
            if a.avatar.isExternal { refs.append(a.avatar) }
        }
        for c in colliders.values {
            if let m = c.mesh, m.isExternal { refs.append(m) }
        }
        return refs
    }

    /// Unique external GUIDs
    var referencedGUIDs: Set<String> {
        Set(externalRefs.compactMap(\.guid))
    }
}

// MARK: - Prefab Parser

struct PrefabParser {

    func parse(yaml: String) -> ParsedPrefab {
        let documents = splitDocuments(yaml)

        var gameObjects: [String: PrefabGameObject] = [:]
        var transforms: [String: PrefabTransform] = [:]
        var meshFilters: [String: PrefabMeshFilter] = [:]
        var meshRenderers: [String: PrefabMeshRenderer] = [:]
        var skinnedRenderers: [String: PrefabSkinnedMeshRenderer] = [:]
        var animators: [String: PrefabAnimator] = [:]
        var colliders: [String: PrefabCollider] = [:]
        var rawDocs: [String: String] = [:]

        for (fileID, classID, content) in documents {
            rawDocs[fileID] = content

            switch classID {
            case .gameObject:
                if let go = parseGameObject(fileID: fileID, content: content) {
                    gameObjects[fileID] = go
                }
            case .transform:
                if let t = parseTransform(fileID: fileID, content: content) {
                    transforms[fileID] = t
                }
            case .meshFilter:
                if let mf = parseMeshFilter(fileID: fileID, content: content) {
                    meshFilters[fileID] = mf
                }
            case .meshRenderer:
                if let mr = parseMeshRenderer(fileID: fileID, content: content) {
                    meshRenderers[fileID] = mr
                }
            case .skinnedMeshRenderer:
                if let sr = parseSkinnedRenderer(fileID: fileID, content: content) {
                    skinnedRenderers[fileID] = sr
                }
            case .animator:
                if let a = parseAnimator(fileID: fileID, content: content) {
                    animators[fileID] = a
                }
            case .meshCollider, .boxCollider, .sphereCollider, .capsuleCollider:
                if let c = parseCollider(fileID: fileID, classID: classID, content: content) {
                    colliders[fileID] = c
                }
            default:
                break
            }
        }

        return ParsedPrefab(
            gameObjects: gameObjects,
            transforms: transforms,
            meshFilters: meshFilters,
            meshRenderers: meshRenderers,
            skinnedRenderers: skinnedRenderers,
            animators: animators,
            colliders: colliders,
            rawDocuments: rawDocs
        )
    }

    // MARK: - Document Splitting

    private func splitDocuments(_ yaml: String) -> [(fileID: String, classID: UnityClassID, content: String)] {
        let headerRegex = try! NSRegularExpression(pattern: #"--- !u!(\d+) &(\d+)"#)
        var results: [(String, UnityClassID, String)] = []
        let lines = yaml.components(separatedBy: .newlines)

        var currentFileID: String?
        var currentClassID: UnityClassID?
        var currentLines: [String] = []

        for line in lines {
            let range = NSRange(line.startIndex..., in: line)
            if let match = headerRegex.firstMatch(in: line, range: range),
               let classR = Range(match.range(at: 1), in: line),
               let idR = Range(match.range(at: 2), in: line) {
                // Save previous document
                if let fid = currentFileID, let cid = currentClassID {
                    results.append((fid, cid, currentLines.joined(separator: "\n")))
                }
                let classNum = Int(line[classR]) ?? -1
                currentClassID = UnityClassID(rawValue: classNum) ?? .unknown
                currentFileID = String(line[idR])
                currentLines = []
            } else {
                currentLines.append(line)
            }
        }
        // Don't forget last document
        if let fid = currentFileID, let cid = currentClassID {
            results.append((fid, cid, currentLines.joined(separator: "\n")))
        }
        return results
    }

    // MARK: - Component Parsers

    private func parseGameObject(fileID: String, content: String) -> PrefabGameObject? {
        let name = extractString(key: "m_Name", from: content) ?? "Unnamed"
        let isActive = extractInt(key: "m_IsActive", from: content) != 0
        let layer = extractInt(key: "m_Layer", from: content) ?? 0
        let tag = extractString(key: "m_TagString", from: content) ?? "Untagged"

        // Extract component references
        let compRegex = try! NSRegularExpression(pattern: #"component:\s*\{fileID:\s*(-?\d+)\}"#)
        let range = NSRange(content.startIndex..., in: content)
        var components: [String] = []
        for match in compRegex.matches(in: content, range: range) {
            if let r = Range(match.range(at: 1), in: content) {
                components.append(String(content[r]))
            }
        }

        return PrefabGameObject(fileID: fileID, name: name, components: components,
                                isActive: isActive, layer: layer, tag: tag)
    }

    private func parseTransform(fileID: String, content: String) -> PrefabTransform? {
        let goID = extractRef(key: "m_GameObject", from: content)?.fileID ?? "0"
        let pos = extractVec3(key: "m_LocalPosition", from: content) ?? (0, 0, 0)
        let rot = extractVec4(key: "m_LocalRotation", from: content) ?? (0, 0, 0, 1)
        let scale = extractVec3(key: "m_LocalScale", from: content) ?? (1, 1, 1)
        let father = extractRef(key: "m_Father", from: content)
        let parentID = father?.fileID != "0" ? father?.fileID : nil

        // Extract children
        let childRegex = try! NSRegularExpression(pattern: #"- \{fileID: (-?\d+)\}"#)
        var children: [String] = []
        if let childSection = extractSection(key: "m_Children", from: content) {
            let range = NSRange(childSection.startIndex..., in: childSection)
            for match in childRegex.matches(in: childSection, range: range) {
                if let r = Range(match.range(at: 1), in: childSection) {
                    children.append(String(childSection[r]))
                }
            }
        }

        return PrefabTransform(
            fileID: fileID, gameObjectID: goID,
            localPosition: pos, localRotation: rot, localScale: scale,
            children: children, parent: parentID
        )
    }

    private func parseMeshFilter(fileID: String, content: String) -> PrefabMeshFilter? {
        let goID = extractRef(key: "m_GameObject", from: content)?.fileID ?? "0"
        let mesh = extractRef(key: "m_Mesh", from: content) ?? .null
        return PrefabMeshFilter(fileID: fileID, gameObjectID: goID, mesh: mesh)
    }

    private func parseMeshRenderer(fileID: String, content: String) -> PrefabMeshRenderer? {
        let goID = extractRef(key: "m_GameObject", from: content)?.fileID ?? "0"
        let materials = extractMaterialList(from: content)
        let castShadows = (extractInt(key: "m_CastShadows", from: content) ?? 1) != 0
        let receiveShadows = (extractInt(key: "m_ReceiveShadows", from: content) ?? 1) != 0
        return PrefabMeshRenderer(fileID: fileID, gameObjectID: goID,
                                  materials: materials, castShadows: castShadows,
                                  receiveShadows: receiveShadows)
    }

    private func parseSkinnedRenderer(fileID: String, content: String) -> PrefabSkinnedMeshRenderer? {
        let goID = extractRef(key: "m_GameObject", from: content)?.fileID ?? "0"
        let materials = extractMaterialList(from: content)
        let mesh = extractRef(key: "m_Mesh", from: content) ?? .null

        // Extract bones list
        let boneRegex = try! NSRegularExpression(pattern: #"- \{fileID: (-?\d+)\}"#)
        var bones: [String] = []
        if let boneSection = extractSection(key: "m_Bones", from: content) {
            let range = NSRange(boneSection.startIndex..., in: boneSection)
            for match in boneRegex.matches(in: boneSection, range: range) {
                if let r = Range(match.range(at: 1), in: boneSection) {
                    bones.append(String(boneSection[r]))
                }
            }
        }

        let rootBone = extractRef(key: "m_RootBone", from: content)?.fileID

        return PrefabSkinnedMeshRenderer(
            fileID: fileID, gameObjectID: goID, materials: materials,
            mesh: mesh, rootBone: rootBone, bones: bones, blendShapeWeights: []
        )
    }

    private func parseAnimator(fileID: String, content: String) -> PrefabAnimator? {
        let goID = extractRef(key: "m_GameObject", from: content)?.fileID ?? "0"
        let controller = extractRef(key: "m_Controller", from: content) ?? .null
        let avatar = extractRef(key: "m_Avatar", from: content) ?? .null
        return PrefabAnimator(fileID: fileID, gameObjectID: goID,
                              controller: controller, avatar: avatar)
    }

    private func parseCollider(fileID: String, classID: UnityClassID, content: String) -> PrefabCollider? {
        let goID = extractRef(key: "m_GameObject", from: content)?.fileID ?? "0"
        let isTrigger = (extractInt(key: "m_IsTrigger", from: content) ?? 0) != 0
        let mesh = extractRef(key: "m_Mesh", from: content)
        let center = extractVec3(key: "m_Center", from: content)
        let size = extractVec3(key: "m_Size", from: content)
        let radius = extractDouble(key: "m_Radius", from: content)
        let height = extractDouble(key: "m_Height", from: content)

        let type: String
        switch classID {
        case .meshCollider: type = "mesh"
        case .boxCollider: type = "box"
        case .sphereCollider: type = "sphere"
        case .capsuleCollider: type = "capsule"
        default: type = "unknown"
        }

        return PrefabCollider(
            fileID: fileID, gameObjectID: goID, colliderType: type,
            isTrigger: isTrigger, mesh: mesh, center: center,
            size: size, radius: radius, height: height
        )
    }

    // MARK: - YAML Value Extractors

    private func extractRef(key: String, from content: String) -> UnityRef? {
        let pattern = key + #":\s*\{fileID:\s*(-?\d+)(?:,\s*guid:\s*([0-9a-f]+))?(?:,\s*type:\s*(\d+))?\s*\}"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)) else {
            return nil
        }
        let fid = Range(match.range(at: 1), in: content).map { String(content[$0]) } ?? "0"
        let guid = Range(match.range(at: 2), in: content).map { String(content[$0]) }
        let type = Range(match.range(at: 3), in: content).flatMap { Int(content[$0]) }
        return UnityRef(fileID: fid, guid: guid, type: type)
    }

    private func extractString(key: String, from content: String) -> String? {
        let pattern = key + #":\s*(.+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
              let r = Range(match.range(at: 1), in: content) else { return nil }
        return String(content[r]).trimmingCharacters(in: .whitespaces)
    }

    private func extractInt(key: String, from content: String) -> Int? {
        extractString(key: key, from: content).flatMap { Int($0) }
    }

    private func extractDouble(key: String, from content: String) -> Double? {
        extractString(key: key, from: content).flatMap { Double($0) }
    }

    private func extractVec3(key: String, from content: String) -> (x: Double, y: Double, z: Double)? {
        let pattern = key + #":\s*\{x:\s*([\d.eE+-]+),\s*y:\s*([\d.eE+-]+),\s*z:\s*([\d.eE+-]+)\}"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
              let xR = Range(match.range(at: 1), in: content),
              let yR = Range(match.range(at: 2), in: content),
              let zR = Range(match.range(at: 3), in: content) else { return nil }
        return (Double(content[xR]) ?? 0, Double(content[yR]) ?? 0, Double(content[zR]) ?? 0)
    }

    private func extractVec4(key: String, from content: String) -> (x: Double, y: Double, z: Double, w: Double)? {
        let pattern = key + #":\s*\{x:\s*([\d.eE+-]+),\s*y:\s*([\d.eE+-]+),\s*z:\s*([\d.eE+-]+),\s*w:\s*([\d.eE+-]+)\}"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
              let xR = Range(match.range(at: 1), in: content),
              let yR = Range(match.range(at: 2), in: content),
              let zR = Range(match.range(at: 3), in: content),
              let wR = Range(match.range(at: 4), in: content) else { return nil }
        return (Double(content[xR]) ?? 0, Double(content[yR]) ?? 0,
                Double(content[zR]) ?? 0, Double(content[wR]) ?? 0)
    }

    private func extractMaterialList(from content: String) -> [UnityRef] {
        let pattern = #"\{fileID:\s*(-?\d+),\s*guid:\s*([0-9a-f]+),\s*type:\s*(\d+)\}"#
        guard let matsSection = extractSection(key: "m_Materials", from: content),
              let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(matsSection.startIndex..., in: matsSection)
        var mats: [UnityRef] = []
        for match in regex.matches(in: matsSection, range: range) {
            let fid = Range(match.range(at: 1), in: matsSection).map { String(matsSection[$0]) } ?? "0"
            let guid = Range(match.range(at: 2), in: matsSection).map { String(matsSection[$0]) }
            let type = Range(match.range(at: 3), in: matsSection).flatMap { Int(matsSection[$0]) }
            mats.append(UnityRef(fileID: fid, guid: guid, type: type))
        }
        return mats
    }

    private func extractSection(key: String, from content: String) -> String? {
        guard let keyRange = content.range(of: key + ":") else { return nil }
        let after = content[keyRange.upperBound...]

        // Find the extent — until next key at same indentation level
        let lines = after.components(separatedBy: .newlines)
        guard let firstLine = lines.first else { return nil }

        // If it's a single-line value, return it
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty && !trimmed.hasPrefix("[") && trimmed != "[]" {
            // Check for array on next lines
        }

        // Collect indented lines (part of this section)
        var section = [firstLine]
        let baseIndent = firstLine.prefix(while: { $0 == " " }).count
        for line in lines.dropFirst() {
            let indent = line.prefix(while: { $0 == " " }).count
            let lt = line.trimmingCharacters(in: .whitespaces)
            if lt.isEmpty { continue }
            if indent > baseIndent || lt.hasPrefix("-") {
                section.append(line)
            } else {
                break
            }
        }
        return section.joined(separator: "\n")
    }
}
