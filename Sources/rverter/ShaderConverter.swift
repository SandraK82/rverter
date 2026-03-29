import Foundation

// MARK: - ShaderLab Parser

struct ShaderProperty {
    let name: String
    let displayName: String
    let type: ShaderPropertyType
    let defaultValue: String

    enum ShaderPropertyType: String, Codable {
        case color, texture2D, texture3D, textureCube, float, range, vector, int

        var glslType: String {
            switch self {
            case .color, .vector: return "vec4"
            case .texture2D: return "sampler2D"
            case .texture3D: return "sampler3D"
            case .textureCube: return "samplerCube"
            case .float, .range: return "float"
            case .int: return "int"
            }
        }
    }
}

enum ShaderType {
    case surface(lighting: String)   // #pragma surface surf Standard
    case vertFrag                    // #pragma vertex vert / #pragma fragment frag
    case custom                      // custom lighting functions
}

struct ParsedShader {
    let name: String
    let properties: [ShaderProperty]
    let cgBlocks: [String]           // raw CGPROGRAM...ENDCG content
    let shaderType: ShaderType
    let tags: [String: String]
    let rawSource: String
}

struct ShaderLabParser {

    func parse(source: String) -> ParsedShader {
        let name = extractShaderName(source)
        let properties = extractProperties(source)
        let cgBlocks = extractCGBlocks(source)
        let shaderType = detectShaderType(cgBlocks)
        let tags = extractTags(source)

        return ParsedShader(
            name: name,
            properties: properties,
            cgBlocks: cgBlocks,
            shaderType: shaderType,
            tags: tags,
            rawSource: source
        )
    }

    private func extractShaderName(_ source: String) -> String {
        let regex = try! NSRegularExpression(pattern: #"Shader\s+"([^"]+)""#)
        let range = NSRange(source.startIndex..., in: source)
        if let match = regex.firstMatch(in: source, range: range),
           let r = Range(match.range(at: 1), in: source) {
            return String(source[r])
        }
        return "Unknown"
    }

    private func extractProperties(_ source: String) -> [ShaderProperty] {
        // Find Properties { ... } block
        guard let propStart = source.range(of: "Properties")?.upperBound,
              let braceStart = source[propStart...].firstIndex(of: "{") else { return [] }

        var depth = 0
        var end = braceStart
        for i in source[braceStart...].indices {
            if source[i] == "{" { depth += 1 }
            if source[i] == "}" { depth -= 1; if depth == 0 { end = i; break } }
        }

        let block = String(source[braceStart...end])
        return parsePropertyLines(block)
    }

    private func parsePropertyLines(_ block: String) -> [ShaderProperty] {
        // Match: _Name ("Display", Type) = default
        // Types: Color, 2D, 3D, Cube, Float, Range(min,max), Vector, Int
        let regex = try! NSRegularExpression(
            pattern: #"(\w+)\s*\(\s*"([^"]*)"\s*,\s*(\w+)(?:\s*\([^)]*\))?\s*\)\s*=\s*([^\n]+)"#,
            options: .anchorsMatchLines
        )
        let range = NSRange(block.startIndex..., in: block)
        var props: [ShaderProperty] = []

        for match in regex.matches(in: block, range: range) {
            guard let nameR = Range(match.range(at: 1), in: block),
                  let displayR = Range(match.range(at: 2), in: block),
                  let typeR = Range(match.range(at: 3), in: block),
                  let defR = Range(match.range(at: 4), in: block) else { continue }

            let name = String(block[nameR])
            if name.hasPrefix("_") == false && name != "HideInInspector" {
                // skip attributes like [HideInInspector]
            }
            let display = String(block[displayR])
            let typeStr = String(block[typeR]).lowercased()
            let def = String(block[defR]).trimmingCharacters(in: .whitespaces)

            let type: ShaderProperty.ShaderPropertyType
            switch typeStr {
            case "color": type = .color
            case "2d": type = .texture2D
            case "3d": type = .texture3D
            case "cube": type = .textureCube
            case "float": type = .float
            case "range": type = .range
            case "vector": type = .vector
            case "int": type = .int
            default: type = .float
            }

            props.append(ShaderProperty(name: name, displayName: display, type: type, defaultValue: def))
        }
        return props
    }

    private func extractCGBlocks(_ source: String) -> [String] {
        var blocks: [String] = []
        var searchStart = source.startIndex

        while let cgStart = source[searchStart...].range(of: "CGPROGRAM") {
            guard let cgEnd = source[cgStart.upperBound...].range(of: "ENDCG") else { break }
            let block = String(source[cgStart.upperBound..<cgEnd.lowerBound])
            blocks.append(block)
            searchStart = cgEnd.upperBound
        }
        return blocks
    }

    private func detectShaderType(_ cgBlocks: [String]) -> ShaderType {
        for block in cgBlocks {
            if block.contains("#pragma surface") {
                let regex = try! NSRegularExpression(pattern: #"#pragma\s+surface\s+\w+\s+(\w+)"#)
                let range = NSRange(block.startIndex..., in: block)
                if let match = regex.firstMatch(in: block, range: range),
                   let r = Range(match.range(at: 1), in: block) {
                    let lighting = String(block[r])
                    if lighting == "Standard" || lighting == "StandardSpecular" {
                        return .surface(lighting: lighting)
                    }
                    return .custom
                }
                return .surface(lighting: "Standard")
            }
            if block.contains("#pragma vertex") && block.contains("#pragma fragment") {
                return .vertFrag
            }
        }
        return .custom
    }

    private func extractTags(_ source: String) -> [String: String] {
        var tags: [String: String] = [:]
        let regex = try! NSRegularExpression(pattern: #""(\w+)"\s*=\s*"([^"]+)""#)
        // Find Tags { ... }
        if let tagsRange = source.range(of: "Tags"),
           let braceStart = source[tagsRange.upperBound...].firstIndex(of: "{") {
            var depth = 0
            var end = braceStart
            for i in source[braceStart...].indices {
                if source[i] == "{" { depth += 1 }
                if source[i] == "}" { depth -= 1; if depth == 0 { end = i; break } }
            }
            let tagBlock = String(source[braceStart...end])
            let range = NSRange(tagBlock.startIndex..., in: tagBlock)
            for match in regex.matches(in: tagBlock, range: range) {
                if let kR = Range(match.range(at: 1), in: tagBlock),
                   let vR = Range(match.range(at: 2), in: tagBlock) {
                    tags[String(tagBlock[kR])] = String(tagBlock[vR])
                }
            }
        }
        return tags
    }
}

// MARK: - HLSL → GLSL Transpiler

struct HLSLTranspiler {

    // Type mappings
    private let typeMap: [(String, String)] = [
        ("float4x4", "mat4"), ("float3x3", "mat3"), ("float2x2", "mat2"),
        ("half4x4", "mat4"), ("half3x3", "mat3"), ("half2x2", "mat2"),
        ("float4", "vec4"), ("float3", "vec3"), ("float2", "vec2"),
        ("half4", "vec4"), ("half3", "vec3"), ("half2", "vec2"),
        ("fixed4", "vec4"), ("fixed3", "vec3"), ("fixed2", "vec2"),
        ("half", "float"), ("fixed", "float"),
    ]

    // Function mappings
    private let funcMap: [(pattern: String, replacement: String)] = [
        (#"tex2D\s*\(\s*(\w+)\s*,\s*([^)]+)\)"#, "texture($1, $2)"),
        (#"tex2Dlod\s*\(\s*(\w+)\s*,\s*([^)]+)\)"#, "textureLod($1, ($2).xy, ($2).w)"),
        (#"texCUBE\s*\(\s*(\w+)\s*,\s*([^)]+)\)"#, "texture($1, $2)"),
        (#"\blerp\b"#, "mix"),
        (#"\bsaturate\s*\(([^)]+)\)"#, "clamp($1, 0.0, 1.0)"),
        (#"\bfrac\b"#, "fract"),
        (#"\bclip\s*\(([^)]+)\)"#, "if (($1) < 0.0) discard"),
        (#"\bddx\b"#, "dFdx"),
        (#"\bddy\b"#, "dFdy"),
        (#"\batan2\b"#, "atan"),
        (#"\brsqrt\s*\(([^)]+)\)"#, "inversesqrt($1)"),
    ]

    // Unity builtin → uniform mappings
    private let builtinMap: [(String, String)] = [
        ("UnityObjectToClipPos(", "u_MVP * ("),
        ("UnityObjectToWorldNormal(", "normalize(mat3(u_Model) * ("),
        ("UNITY_MATRIX_MVP", "u_MVP"),
        ("UNITY_MATRIX_MV", "u_ModelView"),
        ("UNITY_MATRIX_V", "u_View"),
        ("UNITY_MATRIX_P", "u_Projection"),
        ("unity_ObjectToWorld", "u_Model"),
        ("unity_WorldToObject", "u_ModelInverse"),
        ("_Time", "u_Time"),
        ("_SinTime", "u_SinTime"),
        ("_CosTime", "u_CosTime"),
        ("_WorldSpaceCameraPos", "u_CameraPos"),
        ("_WorldSpaceLightPos0", "u_LightPos"),
        ("_LightColor0", "u_LightColor"),
        ("_ProjectionParams", "u_ProjectionParams"),
        ("_ScreenParams", "u_ScreenParams"),
        ("_ZBufferParams", "u_ZBufferParams"),
        ("UNITY_NEAR_CLIP_VALUE", "0.0"),  // GL convention
    ]

    func transpile(_ hlsl: String, properties: [ShaderProperty]) -> String {
        var glsl = hlsl

        // Remove Unity includes
        glsl = removeIncludes(glsl)

        // Remove pragmas
        glsl = removePragmas(glsl)

        // Remove Unity macros
        glsl = removeUnityMacros(glsl)

        // Apply builtin replacements (before type mappings to avoid partial matches)
        for (from, to) in builtinMap {
            glsl = glsl.replacingOccurrences(of: from, with: to)
        }

        // Apply function mappings (regex)
        for (pattern, replacement) in funcMap {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                glsl = regex.stringByReplacingMatches(
                    in: glsl,
                    range: NSRange(glsl.startIndex..., in: glsl),
                    withTemplate: replacement
                )
            }
        }

        // Apply type mappings (word-boundary aware, longest first)
        for (from, to) in typeMap {
            let regex = try! NSRegularExpression(pattern: "\\b\(NSRegularExpression.escapedPattern(for: from))\\b")
            glsl = regex.stringByReplacingMatches(
                in: glsl,
                range: NSRange(glsl.startIndex..., in: glsl),
                withTemplate: to
            )
        }

        // Remove semantics  (: POSITION, : SV_POSITION, : TEXCOORD0, : SV_Target, etc.)
        let semRegex = try! NSRegularExpression(pattern: #"\s*:\s*(?:SV_\w+|POSITION|NORMAL|TEXCOORD\d*|COLOR\d*|TANGENT|BINORMAL|BLENDWEIGHT\d*|BLENDINDICES\d*)"#)
        glsl = semRegex.stringByReplacingMatches(
            in: glsl,
            range: NSRange(glsl.startIndex..., in: glsl),
            withTemplate: ""
        )

        // Handle INTERNAL_DATA
        glsl = glsl.replacingOccurrences(of: "INTERNAL_DATA", with: "")

        // Handle UNITY_INITIALIZE_OUTPUT
        let initRegex = try! NSRegularExpression(pattern: #"UNITY_INITIALIZE_OUTPUT\s*\(\s*\w+\s*,\s*(\w+)\s*\)"#)
        glsl = initRegex.stringByReplacingMatches(
            in: glsl,
            range: NSRange(glsl.startIndex..., in: glsl),
            withTemplate: "")

        // Handle UNITY_INSTANCING_BUFFER blocks - remove them
        let instRegex = try! NSRegularExpression(
            pattern: #"UNITY_INSTANCING_BUFFER_START[\s\S]*?UNITY_INSTANCING_BUFFER_END\s*\(\s*\w+\s*\)"#
        )
        glsl = instRegex.stringByReplacingMatches(
            in: glsl,
            range: NSRange(glsl.startIndex..., in: glsl),
            withTemplate: ""
        )

        // Handle SAMPLE_DEPTH_TEXTURE
        let depthRegex = try! NSRegularExpression(pattern: #"SAMPLE_DEPTH_TEXTURE\s*\(\s*(\w+)\s*,\s*([^)]+)\)"#)
        glsl = depthRegex.stringByReplacingMatches(
            in: glsl, range: NSRange(glsl.startIndex..., in: glsl),
            withTemplate: "texture($1, $2).r"
        )

        // Handle UNITY_DECLARE_DEPTH_TEXTURE
        let declDepthRegex = try! NSRegularExpression(pattern: #"UNITY_DECLARE_DEPTH_TEXTURE\s*\(\s*(\w+)\s*\)\s*;"#)
        glsl = declDepthRegex.stringByReplacingMatches(
            in: glsl, range: NSRange(glsl.startIndex..., in: glsl),
            withTemplate: "uniform sampler2D $1;"
        )

        // Handle UnpackNormal
        glsl = glsl.replacingOccurrences(
            of: "UnpackNormal(",
            with: "((texture_val = ($1), vec3(texture_val.rg * 2.0 - 1.0, sqrt(1.0 - dot(texture_val.rg * 2.0 - 1.0, texture_val.rg * 2.0 - 1.0))))(")
        // Simpler approach: define as a function
        glsl = glsl.replacingOccurrences(of: "UnpackNormal(", with: "rverter_unpackNormal(")

        return glsl
    }

    private func removeIncludes(_ code: String) -> String {
        let regex = try! NSRegularExpression(pattern: #"#include\s+"[^"]+"\s*\n?"#)
        return regex.stringByReplacingMatches(
            in: code, range: NSRange(code.startIndex..., in: code),
            withTemplate: ""
        )
    }

    private func removePragmas(_ code: String) -> String {
        let regex = try! NSRegularExpression(pattern: #"#pragma\s+[^\n]+\n?"#)
        return regex.stringByReplacingMatches(
            in: code, range: NSRange(code.startIndex..., in: code),
            withTemplate: ""
        )
    }

    private func removeUnityMacros(_ code: String) -> String {
        var result = code
        // Remove #ifdef UNITY_PASS_* blocks (keep content)
        let patterns = [
            #"#ifdef\s+UNITY_PASS_\w+\s*\n"#,
            #"#if\s+defined\s*\(LIGHTMAP_ON\)[^\n]*\n[^\n]*\n\s*#else[^\n]*\n"#,
            #"#endif\s*//asel[cd]\s*\n?"#,
            #"#else\s*//asel[cd]\s*\n?"#,
        ]
        for pat in patterns {
            if let regex = try? NSRegularExpression(pattern: pat) {
                result = regex.stringByReplacingMatches(
                    in: result, range: NSRange(result.startIndex..., in: result),
                    withTemplate: ""
                )
            }
        }
        return result
    }
}

// MARK: - GLSL Output Generator

struct GLSLGenerator {
    let parser = ShaderLabParser()
    let transpiler = HLSLTranspiler()

    struct GLSLOutput {
        let vertexShader: String
        let fragmentShader: String
        let params: ShaderParams
        let originalSource: String
    }

    struct ShaderParams: Codable {
        let shaderName: String
        let shaderType: String
        let uniforms: [String: UniformParam]
        let builtinUniforms: [String]

        struct UniformParam: Codable {
            let type: String
            let displayName: String
            let defaultValue: String
            let textureFile: String?
        }
    }

    func convert(shaderSource: String) -> GLSLOutput {
        let parsed = parser.parse(source: shaderSource)
        let mainBlock = parsed.cgBlocks.first ?? ""
        let transpiled = transpiler.transpile(mainBlock, properties: parsed.properties)

        let vertShader: String
        let fragShader: String

        switch parsed.shaderType {
        case .surface(let lighting):
            (vertShader, fragShader) = generateSurfaceShaders(
                transpiled: transpiled,
                properties: parsed.properties,
                lighting: lighting,
                tags: parsed.tags
            )
        case .vertFrag:
            (vertShader, fragShader) = generateVertFragShaders(
                transpiled: transpiled,
                properties: parsed.properties,
                tags: parsed.tags
            )
        case .custom:
            // Best effort — treat as surface shader
            (vertShader, fragShader) = generateSurfaceShaders(
                transpiled: transpiled,
                properties: parsed.properties,
                lighting: "Custom",
                tags: parsed.tags
            )
        }

        let builtins = detectUsedBuiltins(transpiled)

        var uniforms: [String: ShaderParams.UniformParam] = [:]
        for prop in parsed.properties {
            if prop.name.hasPrefix("__") || prop.name == "HideInInspector" { continue }
            uniforms[prop.name] = ShaderParams.UniformParam(
                type: prop.type.glslType,
                displayName: prop.displayName,
                defaultValue: prop.defaultValue,
                textureFile: prop.type == .texture2D || prop.type == .texture3D || prop.type == .textureCube
                    ? "textures/\(prop.name).png"
                    : nil
            )
        }

        let typeStr: String
        switch parsed.shaderType {
        case .surface(let l): typeStr = "surface/\(l)"
        case .vertFrag: typeStr = "vert_frag"
        case .custom: typeStr = "custom"
        }

        let params = ShaderParams(
            shaderName: parsed.name,
            shaderType: typeStr,
            uniforms: uniforms,
            builtinUniforms: builtins
        )

        return GLSLOutput(
            vertexShader: vertShader,
            fragmentShader: fragShader,
            params: params,
            originalSource: shaderSource
        )
    }

    // MARK: - Surface Shader → GLSL

    private func generateSurfaceShaders(
        transpiled: String,
        properties: [ShaderProperty],
        lighting: String,
        tags: [String: String]
    ) -> (String, String) {
        let uniformBlock = generateUniformBlock(properties)
        let helperFunctions = glslHelpers

        // Extract the surf function body
        let surfBody = extractFunction(named: "surf", from: transpiled) ?? transpiled

        // Extract Input struct (available for future use in expanded vert shader)
        _ = extractStruct(named: "Input", from: transpiled)

        // Extract vertex function if present (available for future vert expansion)
        _ = extractFunction(named: "vertexDataFunc", from: transpiled)
            ?? extractFunction(named: "vert", from: transpiled)

        let vert = """
        #version 330 core
        // Auto-transpiled from Unity \(lighting) surface shader
        // Original may require manual adjustment for full accuracy

        layout(location = 0) in vec3 a_Position;
        layout(location = 1) in vec3 a_Normal;
        layout(location = 2) in vec2 a_TexCoord;
        layout(location = 3) in vec4 a_Tangent;

        out vec3 v_WorldPos;
        out vec3 v_WorldNormal;
        out vec2 v_TexCoord;
        out vec4 v_ScreenPos;
        out mat3 v_TBN;

        // Built-in uniforms
        uniform mat4 u_MVP;
        uniform mat4 u_Model;
        uniform mat4 u_View;
        uniform mat4 u_Projection;
        uniform vec4 u_Time;

        \(uniformBlock)

        void main() {
            vec4 worldPos4 = u_Model * vec4(a_Position, 1.0);
            v_WorldPos = worldPos4.xyz;
            v_WorldNormal = normalize(mat3(u_Model) * a_Normal);
            v_TexCoord = a_TexCoord;

            vec3 T = normalize(mat3(u_Model) * a_Tangent.xyz);
            vec3 B = cross(v_WorldNormal, T) * a_Tangent.w;
            v_TBN = mat3(T, B, v_WorldNormal);

            gl_Position = u_MVP * vec4(a_Position, 1.0);
            v_ScreenPos = gl_Position;
        }
        """

        let alphaMode = tags["RenderType"] == "Transparent" ? "BLEND" : "OPAQUE"

        let frag = """
        #version 330 core
        // Auto-transpiled from Unity \(lighting) surface shader
        // Alpha mode: \(alphaMode)

        in vec3 v_WorldPos;
        in vec3 v_WorldNormal;
        in vec2 v_TexCoord;
        in vec4 v_ScreenPos;
        in mat3 v_TBN;

        out vec4 FragColor;

        // Built-in uniforms
        uniform mat4 u_MVP;
        uniform mat4 u_Model;
        uniform mat4 u_View;
        uniform vec4 u_Time;
        uniform vec3 u_CameraPos;
        uniform vec3 u_LightPos;
        uniform vec4 u_LightColor;
        uniform vec4 u_ProjectionParams;
        uniform vec4 u_ScreenParams;

        \(uniformBlock)

        \(helperFunctions)

        // Surface output
        struct SurfaceOutput {
            vec3 Albedo;
            vec3 Normal;
            vec3 Emission;
            float Metallic;
            float Smoothness;
            float Occlusion;
            float Alpha;
        };

        // --- Transpiled shader code ---
        \(surfBody)
        // --- End transpiled code ---

        void main() {
            SurfaceOutput o;
            o.Albedo = vec3(1.0);
            o.Normal = v_WorldNormal;
            o.Emission = vec3(0.0);
            o.Metallic = 0.0;
            o.Smoothness = 0.5;
            o.Occlusion = 1.0;
            o.Alpha = 1.0;

            // Call transpiled surface function
            // (Input struct fields mapped to varyings)
            // surf(IN, o);  // ← adapt call to match transpiled signature

            // Simple PBR-like output
            vec3 N = normalize(o.Normal);
            vec3 V = normalize(u_CameraPos - v_WorldPos);
            vec3 L = normalize(u_LightPos - v_WorldPos);
            float NdotL = max(dot(N, L), 0.0);

            vec3 diffuse = o.Albedo * NdotL * u_LightColor.rgb;
            vec3 ambient = o.Albedo * 0.15;
            vec3 color = (ambient + diffuse) * o.Occlusion + o.Emission;

            FragColor = vec4(color, o.Alpha);
        }
        """

        return (vert, frag)
    }

    // MARK: - Vert/Frag Shader → GLSL

    private func generateVertFragShaders(
        transpiled: String,
        properties: [ShaderProperty],
        tags: [String: String]
    ) -> (String, String) {
        let uniformBlock = generateUniformBlock(properties)
        let helperFunctions = glslHelpers

        // Split into vertex and fragment parts
        let vertFunc = extractFunction(named: "vert", from: transpiled) ?? ""
        let fragFunc = extractFunction(named: "frag", from: transpiled) ?? ""

        // Extract structs
        let structs = extractAllStructs(from: transpiled)

        // Extract global declarations (samplers, uniforms not in Properties)
        let globals = extractGlobals(from: transpiled, properties: properties)

        let vert = """
        #version 330 core
        // Auto-transpiled from Unity vert/frag shader

        layout(location = 0) in vec3 a_Position;
        layout(location = 1) in vec3 a_Normal;
        layout(location = 2) in vec2 a_TexCoord;

        // Built-in uniforms
        uniform mat4 u_MVP;
        uniform mat4 u_Model;
        uniform mat4 u_View;
        uniform vec4 u_Time;

        \(uniformBlock)

        \(helperFunctions)

        \(structs)

        \(globals)

        // --- Transpiled vertex function ---
        \(vertFunc)
        // --- End transpiled code ---
        """

        let frag = """
        #version 330 core
        // Auto-transpiled from Unity vert/frag shader

        out vec4 FragColor;

        // Built-in uniforms
        uniform mat4 u_MVP;
        uniform mat4 u_Model;
        uniform vec4 u_Time;
        uniform vec3 u_CameraPos;
        uniform vec4 u_LightColor;

        \(uniformBlock)

        \(helperFunctions)

        \(structs)

        \(globals)

        // --- Transpiled fragment function ---
        \(fragFunc)
        // --- End transpiled code ---
        """

        return (vert, frag)
    }

    // MARK: - Helpers

    private func generateUniformBlock(_ properties: [ShaderProperty]) -> String {
        var lines: [String] = ["// Material uniforms (from Properties)"]
        for prop in properties {
            if prop.name.hasPrefix("__") { continue }
            lines.append("uniform \(prop.type.glslType) \(prop.name);")
            // Texture scale/offset
            if prop.type == .texture2D {
                lines.append("uniform vec4 \(prop.name)_ST;  // tiling (xy) + offset (zw)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private var glslHelpers: String {
        """
        // Unity compatibility helpers
        vec3 rverter_unpackNormal(vec4 packed) {
            vec2 n = packed.rg * 2.0 - 1.0;
            return vec3(n, sqrt(max(0.0, 1.0 - dot(n, n))));
        }

        float LinearEyeDepth(float z) {
            // Approximation — depends on projection params
            return 1.0 / (u_ProjectionParams.z * z + u_ProjectionParams.w);
        }

        vec3 UnityWorldSpaceViewDir(vec3 worldPos) {
            return u_CameraPos - worldPos;
        }

        vec3 WorldNormalVector(vec3 tangentNormal) {
            return normalize(v_TBN * tangentNormal);
        }
        """
    }

    private func extractFunction(named name: String, from code: String) -> String? {
        // Match: returnType name(...) { ... }
        let pattern = #"(?:void|vec[234]|float|int|mat[234])\s+"# + NSRegularExpression.escapedPattern(for: name) + #"\s*\([^)]*\)\s*\{"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)),
              let startRange = Range(match.range, in: code) else { return nil }

        let funcStart = startRange.lowerBound
        guard let braceStart = code[funcStart...].firstIndex(of: "{") else { return nil }

        var depth = 0
        var end = braceStart
        for i in code[braceStart...].indices {
            if code[i] == "{" { depth += 1 }
            if code[i] == "}" { depth -= 1; if depth == 0 { end = i; break } }
        }
        return String(code[funcStart...end])
    }

    private func extractStruct(named name: String, from code: String) -> String? {
        let pattern = "struct\\s+" + NSRegularExpression.escapedPattern(for: name) + "\\s*\\{"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)),
              let startRange = Range(match.range, in: code) else { return nil }

        let structStart = startRange.lowerBound
        guard let braceStart = code[structStart...].firstIndex(of: "{") else { return nil }

        var depth = 0
        var end = braceStart
        for i in code[braceStart...].indices {
            if code[i] == "{" { depth += 1 }
            if code[i] == "}" { depth -= 1; if depth == 0 { end = i; break } }
        }

        // Include the semicolon after
        let afterBrace = code.index(after: end)
        let endIdx = afterBrace < code.endIndex && code[afterBrace] == ";" ? code.index(after: afterBrace) : afterBrace
        return String(code[structStart..<endIdx])
    }

    private func extractAllStructs(from code: String) -> String {
        let regex = try! NSRegularExpression(pattern: #"struct\s+(\w+)"#)
        let range = NSRange(code.startIndex..., in: code)
        var structs: [String] = []
        for match in regex.matches(in: code, range: range) {
            if let r = Range(match.range(at: 1), in: code) {
                let name = String(code[r])
                if let s = extractStruct(named: name, from: code) {
                    structs.append(s)
                }
            }
        }
        return structs.joined(separator: "\n\n")
    }

    private func extractGlobals(from code: String, properties: [ShaderProperty]) -> String {
        let propNames = Set(properties.map(\.name))
        var globals: [String] = []
        for line in code.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // Match sampler/uniform declarations not in properties
            if (trimmed.hasPrefix("sampler") || trimmed.hasPrefix("uniform")) && trimmed.hasSuffix(";") {
                // Check if it's a property we already declared
                let isProperty = propNames.contains { trimmed.contains($0) }
                if !isProperty {
                    globals.append(trimmed)
                }
            }
        }
        return globals.joined(separator: "\n")
    }

    private func detectUsedBuiltins(_ code: String) -> [String] {
        var used: [String] = []
        let builtins = [
            "u_MVP", "u_Model", "u_View", "u_Projection", "u_ModelView",
            "u_Time", "u_SinTime", "u_CosTime",
            "u_CameraPos", "u_LightPos", "u_LightColor",
            "u_ProjectionParams", "u_ScreenParams", "u_ZBufferParams"
        ]
        for b in builtins {
            if code.contains(b) { used.append(b) }
        }
        return used
    }
}

// MARK: - Material Parameter Extractor

struct MaterialParamExtractor {

    /// Extract instanced parameters from a Unity .mat YAML file
    func extractParams(
        matYAML: String,
        guidToPath: [String: String]
    ) -> [String: Any] {
        var result: [String: Any] = [:]

        // Extract float properties
        let floatRegex = try! NSRegularExpression(pattern: #"-\s+(\w+):\s+([\d.eE+-]+)"#)
        let range = NSRange(matYAML.startIndex..., in: matYAML)

        // Find m_Floats section
        if let floatsRange = matYAML.range(of: "m_Floats:"),
           let colorsStart = matYAML.range(of: "m_Colors:")?.lowerBound ?? matYAML.range(of: "m_BuildTextureStacks:")?.lowerBound {
            let floatsSection = String(matYAML[floatsRange.upperBound..<colorsStart])
            var floats: [String: Double] = [:]
            for match in floatRegex.matches(in: floatsSection, range: NSRange(floatsSection.startIndex..., in: floatsSection)) {
                if let nR = Range(match.range(at: 1), in: floatsSection),
                   let vR = Range(match.range(at: 2), in: floatsSection),
                   let val = Double(floatsSection[vR]) {
                    floats[String(floatsSection[nR])] = val
                }
            }
            result["floats"] = floats
        }

        // Extract color properties
        let colorRegex = try! NSRegularExpression(
            pattern: #"-\s+(\w+):\s+\{r:\s*([\d.eE+-]+),\s*g:\s*([\d.eE+-]+),\s*b:\s*([\d.eE+-]+),\s*a:\s*([\d.eE+-]+)\}"#
        )
        if let colorsRange = matYAML.range(of: "m_Colors:") {
            let colorsSection = String(matYAML[colorsRange.upperBound...])
            var colors: [String: [Double]] = [:]
            for match in colorRegex.matches(in: colorsSection, range: NSRange(colorsSection.startIndex..., in: colorsSection)) {
                if let nR = Range(match.range(at: 1), in: colorsSection),
                   let rR = Range(match.range(at: 2), in: colorsSection),
                   let gR = Range(match.range(at: 3), in: colorsSection),
                   let bR = Range(match.range(at: 4), in: colorsSection),
                   let aR = Range(match.range(at: 5), in: colorsSection) {
                    let name = String(colorsSection[nR])
                    colors[name] = [
                        Double(colorsSection[rR]) ?? 0,
                        Double(colorsSection[gR]) ?? 0,
                        Double(colorsSection[bR]) ?? 0,
                        Double(colorsSection[aR]) ?? 0,
                    ]
                }
            }
            result["colors"] = colors
        }

        // Extract texture references
        let texRegex = try! NSRegularExpression(
            pattern: #"-\s+(\w+):\s*\n\s+m_Texture:\s+\{fileID:\s*-?\d+,\s*guid:\s*([0-9a-f]+)"#
        )
        var textures: [String: String] = [:]
        for match in texRegex.matches(in: matYAML, range: range) {
            if let nR = Range(match.range(at: 1), in: matYAML),
               let gR = Range(match.range(at: 2), in: matYAML) {
                let name = String(matYAML[nR])
                let guid = String(matYAML[gR])
                if let path = guidToPath[guid] {
                    textures[name] = path
                } else {
                    textures[name] = "guid:\(guid)"
                }
            }
        }
        result["textures"] = textures

        return result
    }
}
