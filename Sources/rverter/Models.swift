import Foundation

// MARK: - Asset Types

enum AssetCategory: String, Codable, CaseIterable {
    case mesh
    case texture
    case material
    case shader
    case animation
    case animatorController
    case prefab
    case scene
    case sound
    case font
    case script
    case uiElement
    case blueprint
    case map
    case particleSystem
    case physicsAsset
    case skeleton
    case other

    var displayName: String {
        switch self {
        case .mesh: "Meshes"
        case .texture: "Textures"
        case .material: "Materials"
        case .shader: "Shaders"
        case .animation: "Animations"
        case .animatorController: "Animator Controllers"
        case .prefab: "Prefabs"
        case .scene: "Scenes"
        case .sound: "Sounds"
        case .font: "Fonts"
        case .script: "Scripts"
        case .uiElement: "UI Elements"
        case .blueprint: "Blueprints"
        case .map: "Maps"
        case .particleSystem: "Particle Systems"
        case .physicsAsset: "Physics Assets"
        case .skeleton: "Skeletons"
        case .other: "Other"
        }
    }
}

enum SourceEngine: String, Codable {
    case unity
    case unreal
    case unknown
}

// MARK: - Asset Entry

struct AssetEntry: Codable, Identifiable {
    var id: String { guid ?? path }
    let guid: String?
    let path: String
    let category: AssetCategory
    let fileSize: Int64
    let references: [String]     // GUIDs/paths this asset references
    let referencedBy: [String]   // GUIDs/paths that reference this asset
}

// MARK: - Extraction Manifest

struct ExtractionManifest: Codable {
    let source: String
    let engine: SourceEngine
    let extractedAt: Date
    let totalAssets: Int
    let totalSize: Int64
    let assets: [AssetEntry]
    let categories: [String: [String]]  // category -> [paths]

    func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(self)
        try data.write(to: url)
    }
}

// MARK: - Extraction Job (UI State)

enum JobStatus: Equatable {
    case pending
    case extracting(progress: Double, detail: String)
    case done(assetCount: Int, categories: [String: Int])
    case failed(String)
}

@Observable
final class ExtractionJob: Identifiable {
    let id = UUID()
    let sourceName: String
    let sourceURL: URL
    let engine: SourceEngine
    var status: JobStatus = .pending
    var outputURL: URL?

    init(sourceName: String, sourceURL: URL, engine: SourceEngine) {
        self.sourceName = sourceName
        self.sourceURL = sourceURL
        self.engine = engine
    }
}

// MARK: - Asset Classification

struct AssetClassifier {
    static func classify(path: String, engine: SourceEngine) -> AssetCategory {
        let ext = (path as NSString).pathExtension.lowercased()
        let dir = path.lowercased()

        switch engine {
        case .unity:
            return classifyUnity(ext: ext, dir: dir)
        case .unreal:
            return classifyUnreal(ext: ext, dir: dir)
        case .unknown:
            return classifyByExtension(ext: ext)
        }
    }

    private static func classifyUnity(ext: String, dir: String) -> AssetCategory {
        switch ext {
        case "fbx", "obj", "dae", "3ds", "blend", "max", "ma", "mb":
            return .mesh
        case "png", "jpg", "jpeg", "tga", "psd", "tiff", "tif", "bmp", "gif", "exr", "hdr":
            return .texture
        case "mat":
            return .material
        case "shader", "cginc", "hlsl", "glsl", "shadergraph", "shadersubgraph":
            return .shader
        case "anim":
            return .animation
        case "controller", "overridecontroller":
            return .animatorController
        case "prefab":
            return .prefab
        case "unity":
            return .scene
        case "wav", "mp3", "ogg", "aiff", "flac":
            return .sound
        case "ttf", "otf", "fontsettings":
            return .font
        case "cs":
            return .script
        case "guiskin", "uss", "uxml":
            return .uiElement
        case "physicmaterial", "physicsmaterial2d":
            return .physicsAsset
        case "mask", "avatar":
            return .skeleton
        case "particle", "vfx":
            return .particleSystem
        default:
            if dir.contains("/animation") { return .animation }
            if dir.contains("/mesh") || dir.contains("/model") { return .mesh }
            if dir.contains("/texture") { return .texture }
            if dir.contains("/material") { return .material }
            if dir.contains("/sound") || dir.contains("/audio") { return .sound }
            if dir.contains("/ui") || dir.contains("/gui") { return .uiElement }
            if dir.contains("/shader") { return .shader }
            if dir.contains("/prefab") || dir.contains("/prefs") { return .prefab }
            if dir.contains("/font") { return .font }
            if dir.contains("/particle") || dir.contains("/vfx") || dir.contains("/effect") { return .particleSystem }
            return .other
        }
    }

    private static func classifyUnreal(ext: String, dir: String) -> AssetCategory {
        switch ext {
        case "umap":
            return .map
        case "uasset":
            // Classify by directory convention
            if dir.contains("/mesh") || dir.contains("/staticmesh") || dir.contains("/skeletalmesh") { return .mesh }
            if dir.contains("/texture") { return .texture }
            if dir.contains("/material") { return .material }
            if dir.contains("/animation") || dir.contains("/anim") { return .animation }
            if dir.contains("/blueprint") || dir.contains("/bp_") { return .blueprint }
            if dir.contains("/sound") || dir.contains("/audio") { return .sound }
            if dir.contains("/widget") || dir.contains("/ui") || dir.contains("/hud") { return .uiElement }
            if dir.contains("/font") { return .font }
            if dir.contains("/particle") || dir.contains("/niagara") || dir.contains("/vfx") || dir.contains("/effect") { return .particleSystem }
            if dir.contains("/physics") { return .physicsAsset }
            if dir.contains("/skeleton") { return .skeleton }
            if dir.contains("/shader") { return .shader }
            if dir.contains("/map") || dir.contains("/level") { return .map }
            return .other
        default:
            return classifyByExtension(ext: ext)
        }
    }

    private static func classifyByExtension(ext: String) -> AssetCategory {
        switch ext {
        case "fbx", "obj", "dae", "3ds", "gltf", "glb":
            return .mesh
        case "png", "jpg", "jpeg", "tga", "psd", "tiff", "bmp", "exr", "hdr":
            return .texture
        case "wav", "mp3", "ogg", "aiff", "flac":
            return .sound
        case "ttf", "otf":
            return .font
        default:
            return .other
        }
    }
}

// MARK: - Shell Helper

struct Shell {
    @discardableResult
    static func run(_ command: String, at directory: URL? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        if let directory {
            process.currentDirectoryURL = directory
        }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            throw ExtractionError.shellFailed(command: command, output: output, code: process.terminationStatus)
        }
        return output
    }
}

// MARK: - Errors

enum ExtractionError: LocalizedError {
    case unsupportedFormat(String)
    case shellFailed(command: String, output: String, code: Int32)
    case missingContent(String)
    case ioError(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let fmt):
            return "Unsupported format: \(fmt)"
        case .shellFailed(let cmd, let output, let code):
            return "Command failed (\(code)): \(cmd)\n\(output)"
        case .missingContent(let detail):
            return "Missing content: \(detail)"
        case .ioError(let detail):
            return "I/O error: \(detail)"
        }
    }
}
