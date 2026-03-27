#!/usr/bin/env python3
"""
UAsset binary data extractor for rverter.
Reads material property VALUES, extracts texture pixel data, and mesh geometry
from .uasset files using knowledge of UE5's serialization format.

Based on UE5 source: FPropertyTag, FByteBulkData, FTexturePlatformData,
FStaticMeshLODResources
"""
import struct, json, sys, os, zlib
from pathlib import Path
from typing import Optional
from dataclasses import dataclass, field

# Import the base parser
sys.path.insert(0, os.path.dirname(__file__))
from uasset_parser import UAssetReader, ParsedUAsset


# ============================================================================
# Property Tag Parser — reads UObject serialized properties from export data
# ============================================================================

class PropertyReader:
    """Reads tagged properties from a UObject's serialized data section."""

    def __init__(self, data: bytes, names: list[str], imports: list, exports: list):
        self.data = data
        self.pos = 0
        self.names = names
        self.imports = imports
        self.exports = exports

    def _check(self, n):
        if self.pos + n > len(self.data):
            raise EOFError(f"need {n} at {self.pos}, have {len(self.data)}")

    def r_i32(self):
        self._check(4)
        v = struct.unpack_from('<i', self.data, self.pos)[0]; self.pos += 4; return v

    def r_u32(self):
        self._check(4)
        v = struct.unpack_from('<I', self.data, self.pos)[0]; self.pos += 4; return v

    def r_u8(self):
        self._check(1)
        v = self.data[self.pos]; self.pos += 1; return v

    def r_u16(self):
        self._check(2)
        v = struct.unpack_from('<H', self.data, self.pos)[0]; self.pos += 2; return v

    def r_f32(self):
        self._check(4)
        v = struct.unpack_from('<f', self.data, self.pos)[0]; self.pos += 4; return v

    def r_i64(self):
        self._check(8)
        v = struct.unpack_from('<q', self.data, self.pos)[0]; self.pos += 8; return v

    def r_guid(self):
        self._check(16)
        g = self.data[self.pos:self.pos+16].hex(); self.pos += 16; return g

    def r_fname(self) -> str:
        idx = self.r_i32()
        extra = self.r_i32()
        if 0 <= idx < len(self.names):
            name = self.names[idx]
            return f"{name}_{extra-1}" if extra > 0 else name
        return f"__name_{idx}"

    def r_fstring(self) -> str:
        length = self.r_i32()
        if length == 0:
            return ""
        if abs(length) > 1_000_000:
            raise ValueError(f"bad fstring len {length}")
        if length > 0:
            s = self.data[self.pos:self.pos+length].decode('utf-8', errors='replace').rstrip('\0')
            self.pos += length
        else:
            n = -length
            s = self.data[self.pos:self.pos+n*2].decode('utf-16-le', errors='replace').rstrip('\0')
            self.pos += n * 2
        return s

    def resolve_index(self, idx: int):
        """Resolve FPackageIndex to import/export name."""
        if idx == 0:
            return None
        if idx < 0:
            i = -idx - 1
            return self.imports[i]["object_name"] if i < len(self.imports) else None
        i = idx - 1
        return self.exports[i]["object_name"] if i < len(self.exports) else None

    def read_properties(self) -> dict:
        """Read all tagged properties until None terminator.
        Uses UE4/5.0 format: FName Name, FName Type, i32 Size, i32 ArrayIndex,
        [FName StructType for structs], [FName InnerType for arrays],
        [optional guid], then data."""
        props = {}
        for _ in range(10000):
            try:
                name = self.r_fname()
            except (EOFError, struct.error):
                break

            if name == "None" or name.startswith("__name_"):
                break

            try:
                prop_type = self.r_fname()
                size = self.r_i32()
                array_index = self.r_i32()

                struct_type = None
                inner_type = None
                enum_type = None

                if prop_type == "StructProperty":
                    struct_type = self.r_fname()
                    self.r_guid()  # StructGuid
                elif prop_type == "ArrayProperty":
                    inner_type = self.r_fname()
                elif prop_type == "SetProperty":
                    inner_type = self.r_fname()
                elif prop_type == "MapProperty":
                    inner_type = self.r_fname()
                    self.r_fname()  # value type
                elif prop_type == "EnumProperty":
                    enum_type = self.r_fname()
                elif prop_type == "BoolProperty":
                    # Bool value is stored here, not in data
                    bool_val = self.r_u8()
                    props[name] = {"type": "BoolProperty", "value": bool_val != 0}
                    # Read and skip the property guid if present
                    has_guid = self.r_u8()
                    if has_guid:
                        self.r_guid()
                    continue

                # HasPropertyGuid
                has_guid = self.r_u8()
                if has_guid:
                    self.r_guid()

                # Read value data
                data_start = self.pos
                value = self._read_property_value(prop_type, size, struct_type or inner_type or name)
                # Ensure we advance exactly 'size' bytes
                self.pos = data_start + size

                key = f"{name}[{array_index}]" if array_index > 0 else name
                props[key] = {"type": prop_type, "value": value, "struct": struct_type, "inner": inner_type}

            except (EOFError, struct.error, ValueError):
                break

        return props

    def _read_property_value(self, prop_type: str, size: int, name: str):
        start = self.pos
        try:
            if prop_type == "FloatProperty":
                return round(self.r_f32(), 6)
            elif prop_type == "DoubleProperty":
                self._check(8)
                v = struct.unpack_from('<d', self.data, self.pos)[0]; self.pos += 8
                return round(v, 6)
            elif prop_type == "IntProperty":
                return self.r_i32()
            elif prop_type == "UInt32Property":
                return self.r_u32()
            elif prop_type == "BoolProperty":
                # Bool value is in the flags byte, not in data
                return True  # The flags BoolTrue bit determines this
            elif prop_type == "NameProperty":
                return self.r_fname()
            elif prop_type == "StrProperty":
                return self.r_fstring()
            elif prop_type == "ObjectProperty" or prop_type == "SoftObjectProperty":
                idx = self.r_i32()
                return self.resolve_index(idx)
            elif prop_type == "StructProperty":
                return self._read_struct(size, name)
            elif prop_type == "ArrayProperty":
                return self._read_array(size, name)
            elif prop_type == "EnumProperty":
                return self.r_fname()
            elif prop_type == "ByteProperty":
                if size == 1:
                    return self.r_u8()
                else:
                    return self.r_fname()  # enum as FName
            elif prop_type == "TextProperty":
                self.pos = start + size  # skip
                return "<text>"
            elif prop_type == "MapProperty":
                self.pos = start + size  # skip
                return "<map>"
            elif prop_type == "SetProperty":
                self.pos = start + size  # skip
                return "<set>"
            else:
                # Unknown type, skip
                self.pos = start + size
                return f"<{prop_type}:{size}B>"
        except (EOFError, struct.error):
            self.pos = start + size  # skip on error
            return None

    def _read_struct(self, size: int, name: str):
        start = self.pos
        # Try known struct types
        if "ParameterValue" in name or "ParameterInfo" in name:
            return self._read_material_param_struct(size)
        elif name in ("LinearColor", "Color"):
            r, g, b, a = self.r_f32(), self.r_f32(), self.r_f32(), self.r_f32()
            return [round(r, 4), round(g, 4), round(b, 4), round(a, 4)]
        elif name in ("Vector", "Rotator"):
            x, y, z = self.r_f32(), self.r_f32(), self.r_f32()
            return [round(x, 4), round(y, 4), round(z, 4)]
        elif name == "Vector2D":
            x, y = self.r_f32(), self.r_f32()
            return [round(x, 4), round(y, 4)]
        elif name == "Guid":
            return self.r_guid()
        else:
            # Try reading as tagged properties (nested struct)
            try:
                nested = self.read_properties()
                if nested:
                    return nested
            except:
                pass
            self.pos = start + size
            return f"<struct:{size}B>"

    def _read_material_param_struct(self, size):
        start = self.pos
        try:
            # FMaterialParameterInfo + value + FGuid
            param_name = self.r_fname()
            association = self.r_u8()
            index = self.r_i32()

            # Read the value — could be float, FLinearColor, or object ref
            remaining = size - (self.pos - start)
            if remaining >= 20:  # FLinearColor(16) + FGuid(16) minimum
                r, g, b, a = self.r_f32(), self.r_f32(), self.r_f32(), self.r_f32()
                guid = self.r_guid()
                return {"param": param_name, "color": [round(r,4), round(g,4), round(b,4), round(a,4)]}
            elif remaining >= 8:  # float(4) + FGuid(16)
                val = self.r_f32()
                guid = self.r_guid()
                return {"param": param_name, "value": round(val, 6)}
            else:
                self.pos = start + size
                return {"param": param_name}
        except:
            self.pos = start + size
            return None

    def _read_array(self, size: int, name: str):
        start = self.pos
        try:
            inner_type = self.r_fname()  # inner type for arrays
            count = self.r_i32()
            if count < 0 or count > 100000:
                self.pos = start + size
                return []

            items = []
            for _ in range(min(count, 100)):
                if self.pos >= start + size:
                    break
                if inner_type == "StructProperty":
                    item = self._read_material_param_struct(size // max(count, 1))
                elif inner_type == "ObjectProperty":
                    idx = self.r_i32()
                    item = self.resolve_index(idx)
                elif inner_type == "FloatProperty":
                    item = round(self.r_f32(), 6)
                elif inner_type == "IntProperty":
                    item = self.r_i32()
                else:
                    break
                if item is not None:
                    items.append(item)
            self.pos = start + size
            return items
        except:
            self.pos = start + size
            return []


# ============================================================================
# BulkData Reader — extracts binary payloads from .uasset or .ubulk
# ============================================================================

BULKDATA_PayloadAtEndOfFile = 1 << 0
BULKDATA_CompressedZLIB = 1 << 1
BULKDATA_PayloadInSeparateFile = 1 << 8
BULKDATA_OptionalPayload = 1 << 11
BULKDATA_Size64Bit = 1 << 13


@dataclass
class BulkDataInfo:
    flags: int
    element_count: int
    size_on_disk: int
    offset: int
    is_inline: bool
    is_in_ubulk: bool
    is_compressed: bool


def read_bulk_data_header(data: bytes, pos: int) -> tuple[BulkDataInfo, int]:
    """Read FByteBulkData header, return (info, new_pos)."""
    flags = struct.unpack_from('<I', data, pos)[0]; pos += 4

    if flags & BULKDATA_Size64Bit:
        element_count = struct.unpack_from('<q', data, pos)[0]; pos += 8
        size_on_disk = struct.unpack_from('<q', data, pos)[0]; pos += 8
        offset = struct.unpack_from('<q', data, pos)[0]; pos += 8
    else:
        element_count = struct.unpack_from('<i', data, pos)[0]; pos += 4
        size_on_disk = struct.unpack_from('<i', data, pos)[0]; pos += 4
        offset = struct.unpack_from('<q', data, pos)[0]; pos += 8

    is_inline = not (flags & BULKDATA_PayloadAtEndOfFile) and not (flags & BULKDATA_PayloadInSeparateFile)
    is_in_ubulk = bool(flags & BULKDATA_PayloadInSeparateFile)
    is_compressed = bool(flags & BULKDATA_CompressedZLIB)

    info = BulkDataInfo(
        flags=flags, element_count=element_count, size_on_disk=size_on_disk,
        offset=offset, is_inline=is_inline, is_in_ubulk=is_in_ubulk,
        is_compressed=is_compressed,
    )
    return info, pos


def read_bulk_payload(bulk: BulkDataInfo, uasset_data: bytes, ubulk_path: Optional[str] = None) -> Optional[bytes]:
    """Read the actual binary payload from inline, end-of-file, or .ubulk."""
    if bulk.size_on_disk <= 0:
        return None

    if bulk.is_in_ubulk:
        if not ubulk_path or not os.path.exists(ubulk_path):
            return None
        with open(ubulk_path, 'rb') as f:
            f.seek(bulk.offset)
            raw = f.read(bulk.size_on_disk)
    elif bulk.is_inline:
        return None  # inline data is right after the header, handled differently
    else:
        # At end of file or at absolute offset
        if bulk.offset >= 0 and bulk.offset + bulk.size_on_disk <= len(uasset_data):
            raw = uasset_data[bulk.offset:bulk.offset + bulk.size_on_disk]
        else:
            return None

    if bulk.is_compressed:
        try:
            return zlib.decompress(raw)
        except:
            return raw
    return raw


# ============================================================================
# Texture Extractor — reads pixel data from texture .uassets
# ============================================================================

# Common UE pixel formats
PIXEL_FORMATS = {
    2: ("PF_DXT1", "BC1", 8),    # 8 bytes per 4x4 block
    3: ("PF_DXT3", "BC2", 16),
    4: ("PF_DXT5", "BC3", 16),
    5: ("PF_BGRA8", "RGBA", 4),  # 4 bytes per pixel
    10: ("PF_G8", "Gray", 1),
    13: ("PF_BC5", "BC5", 16),
    25: ("PF_BC7", "BC7", 16),
    28: ("PF_ASTC_4x4", "ASTC4", 16),
    36: ("PF_BC4", "BC4", 8),
}


def extract_texture_info(uasset_path: str) -> Optional[dict]:
    """Extract texture metadata and pixel data location from a texture .uasset."""
    reader = UAssetReader(uasset_path)
    result = reader.parse()
    if not result or result.class_type != "texture":
        return None

    data = reader.data
    info = {
        "width": 0, "height": 0, "format": "unknown",
        "mips": [], "has_ubulk": False,
    }

    # Check for .ubulk companion
    ubulk_path = uasset_path.replace(".uasset", ".ubulk")
    if os.path.exists(ubulk_path):
        info["has_ubulk"] = True

    # Find texture export data and scan for platform data
    for exp in reader._exports:
        if exp["serial_size"] > 0 and exp["serial_offset"] > 0:
            offset = exp["serial_offset"]
            end = offset + exp["serial_size"]
            if end > len(data):
                continue

            # Try to find FTexturePlatformData pattern
            # It starts with: SizeX(i32), SizeY(i32), PackedData(u32), PixelFormat(FName)
            chunk = data[offset:end]

            # Heuristic: scan for reasonable width/height followed by valid pixel format
            for scan in range(0, min(len(chunk) - 20, 2000), 4):
                w = struct.unpack_from('<i', chunk, scan)[0]
                h = struct.unpack_from('<i', chunk, scan + 4)[0]
                if 4 <= w <= 16384 and 4 <= h <= 16384 and w % 4 == 0 and h % 4 == 0:
                    # Could be texture dimensions
                    packed = struct.unpack_from('<I', chunk, scan + 8)[0]
                    num_slices = packed & 0x1FFFFFFF

                    if num_slices <= 6:  # reasonable (1 for 2D, 6 for cubemap)
                        info["width"] = w
                        info["height"] = h
                        info["num_slices"] = num_slices

                        # Read pixel format (stored as FName)
                        fmt_idx = struct.unpack_from('<i', chunk, scan + 12)[0]
                        if 0 <= fmt_idx < len(reader._names):
                            info["format"] = reader._names[fmt_idx]
                        else:
                            info["format_id"] = fmt_idx

                        # Try to read mip count and bulk data
                        mip_pos = scan + 20
                        mip_count = struct.unpack_from('<i', chunk, mip_pos)[0] if mip_pos + 4 < len(chunk) else 0
                        if 1 <= mip_count <= 20:
                            info["mip_count"] = mip_count
                        break

    return info


# ============================================================================
# Material Value Extractor — reads actual parameter values from export data
# ============================================================================

def extract_material_values(uasset_path: str) -> Optional[dict]:
    """Extract material parameter values from a MaterialInstance .uasset."""
    reader = UAssetReader(uasset_path)
    result = reader.parse()
    if not result:
        return None

    data = reader.data
    values = {
        "scalars": {},
        "vectors": {},
        "textures": {},
        "properties": {},
    }

    for exp in reader._exports:
        if exp["serial_size"] <= 0 or exp["serial_offset"] <= 0:
            continue

        offset = exp["serial_offset"]
        size = exp["serial_size"]
        if offset + size > len(data):
            continue

        chunk = data[offset:offset + size]

        # Read tagged properties from export data
        # Properties start at the beginning of the export chunk
        try:
            prop_reader = PropertyReader(chunk, reader._names, reader._imports, reader._exports)
            prop_reader.pos = 0
            props = prop_reader.read_properties()
            if props:
                values["properties"].update(props)
        except:
            pass

    # Post-process: extract scalar/vector/texture from property arrays
    for key, prop in values["properties"].items():
        val = prop.get("value")
        if isinstance(val, list):
            for item in val:
                if isinstance(item, dict):
                    pname = item.get("param", "")
                    if "value" in item:
                        values["scalars"][pname] = item["value"]
                    elif "color" in item:
                        values["vectors"][pname] = item["color"]
                elif isinstance(item, str) and item:
                    # Object reference (texture)
                    values["textures"][key] = item

    return values


# ============================================================================
# Main CLI
# ============================================================================

def main():
    if len(sys.argv) < 3:
        print("Usage:", file=sys.stderr)
        print("  uasset_extractor.py material <file.uasset>  - Extract material values", file=sys.stderr)
        print("  uasset_extractor.py texture <file.uasset>   - Extract texture info", file=sys.stderr)
        print("  uasset_extractor.py scan <content_dir>      - Deep scan all materials", file=sys.stderr)
        sys.exit(1)

    mode = sys.argv[1]
    target = sys.argv[2]

    if mode == "material":
        result = extract_material_values(target)
        print(json.dumps(result, indent=2, default=str))

    elif mode == "texture":
        result = extract_texture_info(target)
        print(json.dumps(result, indent=2, default=str))

    elif mode == "scan":
        # Deep scan: extract material values for all materials in project
        results = {}
        for root, dirs, files in os.walk(target):
            for f in files:
                if not f.endswith('.uasset'):
                    continue
                path = os.path.join(root, f)
                try:
                    reader = UAssetReader(path)
                    parsed = reader.parse()
                    if not parsed:
                        continue
                    if parsed.class_type in ("material", "material_instance"):
                        vals = extract_material_values(path)
                        if vals and (vals["scalars"] or vals["vectors"]):
                            name = f.replace(".uasset", "")
                            results[name] = vals
                    elif parsed.class_type == "texture":
                        info = extract_texture_info(path)
                        if info and info["width"] > 0:
                            name = f.replace(".uasset", "")
                            results[name] = info
                except:
                    continue

        print(json.dumps(results, indent=2, default=str))


if __name__ == "__main__":
    main()
