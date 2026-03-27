#!/usr/bin/env python3
"""
UAsset parser for rverter — extracts metadata, references, and material properties
from Unreal Engine .uasset files. Based on UE5 source FPackageFileSummary.
"""
import struct, json, sys, os
from dataclasses import dataclass, field, asdict
from typing import Optional

PACKAGE_FILE_TAG = 0x9E2A83C1

@dataclass
class ParsedUAsset:
    path: str
    package_name: str
    engine_version: str
    class_type: str = "unknown"
    names: list = field(default_factory=list)
    imports: list = field(default_factory=list)
    exports: list = field(default_factory=list)
    references: list = field(default_factory=list)
    material_params: dict = field(default_factory=dict)


class UAssetReader:
    def __init__(self, filepath: str):
        self.filepath = filepath
        self.data = open(filepath, 'rb').read()
        self.size = len(self.data)
        self.pos = 0
        self._names: list[str] = []
        self._imports = []
        self._exports = []

    def _check(self, n=4):
        if self.pos + n > self.size:
            raise ValueError(f"EOF at {self.pos}, need {n}, have {self.size}")

    def r_i32(self):
        self._check(4)
        v = struct.unpack_from('<i', self.data, self.pos)[0]; self.pos += 4; return v
    def r_u32(self):
        self._check(4)
        v = struct.unpack_from('<I', self.data, self.pos)[0]; self.pos += 4; return v
    def r_i64(self):
        self._check(8)
        v = struct.unpack_from('<q', self.data, self.pos)[0]; self.pos += 8; return v
    def r_f32(self):
        self._check(4)
        v = struct.unpack_from('<f', self.data, self.pos)[0]; self.pos += 4; return v
    def r_guid(self):
        self._check(16)
        raw = self.data[self.pos:self.pos+16]; self.pos += 16; return raw.hex()
    def skip(self, n):
        self.pos += n

    def r_fstring(self):
        length = self.r_i32()
        if length == 0: return ""
        if abs(length) > 1_000_000:
            raise ValueError(f"FString length {length} too large at {self.pos-4}")
        if length < 0:
            n = -length
            self._check(n * 2)
            s = self.data[self.pos:self.pos+n*2].decode('utf-16-le', errors='replace').rstrip('\0')
            self.pos += n * 2
        else:
            self._check(length)
            s = self.data[self.pos:self.pos+length].decode('utf-8', errors='replace').rstrip('\0')
            self.pos += length
        return s

    def r_fname(self):
        idx = self.r_i32()
        extra = self.r_i32()
        if 0 <= idx < len(self._names):
            name = self._names[idx]
            return f"{name}_{extra-1}" if extra > 0 else name
        return f"__name_{idx}"

    def parse(self) -> Optional[ParsedUAsset]:
        self.pos = 0
        if self.r_u32() != PACKAGE_FILE_TAG:
            return None

        legacy_ver = self.r_i32()
        if legacy_ver >= 0:
            return None

        if legacy_ver != -4:
            self.r_i32()  # legacy UE3

        ver_ue4 = self.r_i32()
        ver_ue5 = self.r_i32() if legacy_ver <= -8 else 0
        self.r_i32()  # licensee

        # Custom versions
        if legacy_ver <= -2:
            cv_count = self.r_i32()
            if cv_count < 0 or cv_count > 1000:
                return None
            self.skip(cv_count * 20)  # guid(16) + version(4)

        total_header = self.r_i32()
        if total_header < 0 or total_header > self.size:
            return None

        package_name = self.r_fstring()
        self.r_u32()  # package flags

        name_count = self.r_i32()
        name_offset = self.r_i32()

        if name_offset < 0 or name_offset > self.size or name_count < 0 or name_count > 500_000:
            return None

        # SoftObjectPaths: only UE5 >= 1008
        if ver_ue5 >= 1008:
            self.r_i32(); self.r_i32()  # soft object paths count/offset

        loc_id = self.r_fstring()  # localization id

        gather_count = self.r_i32()
        gather_offset = self.r_i32()

        export_count = self.r_i32()
        export_offset = self.r_i32()
        import_count = self.r_i32()
        import_offset = self.r_i32()

        if any(v < 0 or v > self.size for v in [export_offset, import_offset]):
            return None
        if export_count < 0 or export_count > 100_000 or import_count < 0 or import_count > 100_000:
            return None

        self.r_i32()  # depends offset
        self.r_i32(); self.r_i32()  # soft package refs
        self.r_i32()  # searchable names
        self.r_i32()  # thumbnail
        self.r_guid()  # guid

        # PersistentGuid + OwnerPersistentGuid are editor-only (#if WITH_EDITORONLY_DATA)
        # Try reading them, but validate via generations count
        saved_pos = self.pos
        extra_guids = 0
        if ver_ue4 >= 517:
            extra_guids += 1  # PersistentGuid
        if 517 <= ver_ue4 < 519:
            extra_guids += 1  # OwnerPersistentGuid

        # Try with GUIDs first
        self.skip(extra_guids * 16)
        test_gen = struct.unpack_from('<i', self.data, self.pos)[0] if self.pos + 4 <= self.size else -1
        if test_gen < 0 or test_gen > 100:
            # Invalid generations count → GUIDs were not present, backtrack
            self.pos = saved_pos

        gen_count = self.r_i32()
        if gen_count < 0 or gen_count > 100:
            return None
        for _ in range(gen_count):
            self.r_i32(); self.r_i32()

        engine_ver = f"UE{5 if ver_ue5 > 0 else 4}"

        # -- Name Table --
        self._names = []
        if name_offset > 0 and name_count > 0:
            self.pos = name_offset
            for _ in range(name_count):
                try:
                    s = self.r_fstring()
                    self.r_u32()  # hash
                    self._names.append(s)
                except:
                    break

        # -- Import Table --
        self._imports = []
        if import_offset > 0 and import_count > 0:
            self.pos = import_offset
            for _ in range(import_count):
                try:
                    class_pkg = self.r_fname()
                    class_name = self.r_fname()
                    outer_idx = self.r_i32()
                    obj_name = self.r_fname()
                    if ver_ue4 >= 520:
                        self.r_fname()  # package name
                    if ver_ue5 >= 1007:
                        self.r_i32()
                    self._imports.append({
                        "class_package": class_pkg,
                        "class_name": class_name,
                        "outer_index": outer_idx,
                        "object_name": obj_name,
                    })
                except:
                    break

        # -- Export Table --
        self._exports = []
        if export_offset > 0 and export_count > 0:
            self.pos = export_offset
            for _ in range(export_count):
                try:
                    class_idx = self.r_i32()
                    super_idx = self.r_i32()
                    self.r_i32()  # template
                    outer_idx = self.r_i32()
                    obj_name = self.r_fname()
                    self.r_u32()  # flags
                    serial_size = self.r_i64()
                    serial_offset = self.r_i64()
                    self.r_i32(); self.r_i32(); self.r_i32()  # forced/client/server
                    self.r_guid()
                    if ver_ue4 >= 365: self.r_i32()
                    self.r_u32()
                    if ver_ue4 >= 485: self.r_i32()
                    if ver_ue4 >= 510: self.r_i32()
                    if ver_ue5 >= 1003: self.r_i32()
                    if ver_ue4 >= 516:
                        self.r_i32(); self.r_i32(); self.r_i32(); self.r_i32()

                    # Resolve class name from the class_index
                    class_name = "unknown"
                    if class_idx < 0:
                        imp_idx = -class_idx - 1
                        if 0 <= imp_idx < len(self._imports):
                            class_name = self._imports[imp_idx]["object_name"]
                    elif class_idx > 0:
                        exp_idx = class_idx - 1
                        # Self-referencing or forward reference — use name
                        class_name = obj_name

                    self._exports.append({
                        "class_index": class_idx,
                        "class_name": class_name,
                        "object_name": obj_name,
                        "serial_size": int(serial_size),
                        "serial_offset": int(serial_offset),
                    })
                except:
                    break

        # -- Build result --
        result = ParsedUAsset(
            path=self.filepath,
            package_name=package_name,
            engine_version=engine_ver,
        )
        result.names = list(self._names)
        result.imports = list(self._imports)
        result.exports = list(self._exports)

        # References from imports
        refs = set()
        for imp in self._imports:
            for key in ("class_package", "object_name"):
                val = imp[key]
                if val.startswith("/Game/") or val.startswith("/Engine/"):
                    refs.add(val)
        result.references = sorted(refs)

        # Class type: prioritize EXPORT class names (the actual object type)
        result.class_type = self._detect_class_type()

        # Material params
        if result.class_type in ("material", "material_instance"):
            result.material_params = self._extract_material_params()

        return result

    def _detect_class_type(self):
        """Detect asset class — export classes take priority over imports."""
        export_classes = set()
        for exp in self._exports:
            cn = exp.get("class_name", "")
            if cn and cn != "unknown":
                export_classes.add(cn)

        # Check exports first (this IS the asset)
        for cn in export_classes:
            if cn in ("SkeletalMesh", "SkeletonMesh"): return "skeletal_mesh"
            if cn == "StaticMesh": return "static_mesh"
            if cn == "MaterialInstanceConstant": return "material_instance"
            if cn == "Material": return "material"
            if cn == "Texture2D": return "texture"
            if cn in ("AnimSequence", "AnimMontage", "BlendSpace", "BlendSpace1D"): return "animation"
            if cn == "Skeleton": return "skeleton"
            if cn == "PhysicsAsset": return "physics"
            if cn in ("BlueprintGeneratedClass", "WidgetBlueprintGeneratedClass"): return "blueprint"
            if cn == "AnimBlueprintGeneratedClass": return "animation"

        # Fallback: check import class names (referenced types)
        for imp in self._imports:
            cn = imp["class_name"]
            if cn == "SkeletalMesh": return "skeletal_mesh"
            if cn == "StaticMesh": return "static_mesh"

        # Heuristic from package path
        pkg = self._exports[0]["object_name"] if self._exports else ""
        if "Anim" in pkg: return "animation"
        if "BP_" in pkg or "Blueprint" in pkg: return "blueprint"

        return "unknown"

    def _extract_material_params(self):
        params = {"scalars": {}, "vectors": {}, "texture_refs": [], "property_names": [], "parent_material": None}

        # Material-specific property names (exclude mesh/generic properties)
        mat_keywords = {
            "BaseColor", "BaseColour", "Metallic", "Roughness", "Specular",
            "Normal", "Emissive", "EmissiveColor", "EmissiveBrightness",
            "Opacity", "OpacityMask", "OpacityMaskClipValue",
            "Occlusion", "AmbientOcclusion", "Subsurface", "SubsurfaceColor",
            "ClearCoat", "ClearCoatRoughness", "Anisotropy",
            "Albedo", "Tint", "ColorOverlay",
        }
        for name in self._names:
            if name in mat_keywords or any(name.startswith(kw) for kw in mat_keywords):
                params["property_names"].append(name)

        # Texture refs from imports
        for imp in self._imports:
            cn = imp["class_name"]
            if cn in ("Texture2D", "TextureCube", "TextureRenderTarget2D", "VolumeTexture"):
                params["texture_refs"].append({
                    "name": imp["object_name"],
                    "class": cn,
                })

        # Parent material from imports
        for imp in self._imports:
            cn = imp["class_name"]
            on = imp["object_name"]
            if cn in ("Material", "MaterialInstanceConstant") and on.startswith("/Game/"):
                params["parent_material"] = on
                break

        return params


def parse_project(content_dir: str) -> dict:
    """Parse all uassets in a project."""
    project = {"assets": {}, "materials": {}, "meshes": {}, "textures": {}}

    for root, dirs, files in os.walk(content_dir):
        for f in files:
            if not f.endswith('.uasset'):
                continue
            filepath = os.path.join(root, f)
            rel = os.path.relpath(filepath, content_dir).replace("\\", "/")
            game_path = "/Game/" + rel.replace(".uasset", "")

            try:
                reader = UAssetReader(filepath)
                result = reader.parse()
            except Exception:
                continue
            if not result:
                continue

            project["assets"][game_path] = {
                "type": result.class_type,
                "name": f.replace(".uasset", ""),
                "file": rel,
                "references": result.references,
            }

            if result.class_type in ("material", "material_instance"):
                project["materials"][game_path] = {
                    "type": result.class_type,
                    "params": result.material_params,
                    "references": result.references,
                }
            elif "mesh" in result.class_type:
                mat_refs = [r for r in result.references
                           if any(x in r for x in ("/Materials/", "/MI_"))]
                project["meshes"][game_path] = {
                    "type": result.class_type,
                    "materials": mat_refs,
                }
            elif result.class_type == "texture":
                project["textures"][game_path] = {"file": rel}

    return project


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage: uasset_parser.py <file.uasset | content_dir>", file=sys.stderr)
        sys.exit(1)

    target = sys.argv[1]
    if os.path.isdir(target):
        result = parse_project(target)
    else:
        reader = UAssetReader(target)
        parsed = reader.parse()
        result = asdict(parsed) if parsed else {"error": f"Failed to parse {target}"}

    print(json.dumps(result, indent=2, default=str))
