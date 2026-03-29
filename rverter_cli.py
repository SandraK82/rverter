#!/usr/bin/env python3
"""rverter CLI — extract Unity/Unreal assets from the command line."""
import argparse, sys, os, json

from rverter_app.core.engine import detect_input, extract


def main():
    parser = argparse.ArgumentParser(
        prog="rverter",
        description="Extract and convert Unity/Unreal game assets to engine-agnostic formats (glTF, PNG, GLSL).",
    )
    parser.add_argument("input", help="Path to .unitypackage, Unreal project folder, or ZIP archive")
    parser.add_argument("-o", "--output", help="Output directory (default: <input>_extracted)")
    parser.add_argument("-q", "--quiet", action="store_true", help="Suppress progress output")
    parser.add_argument("--json", action="store_true", help="Output results as JSON")
    args = parser.parse_args()

    input_path = os.path.abspath(args.input)
    if not os.path.exists(input_path):
        print(f"Error: {input_path} does not exist", file=sys.stderr)
        sys.exit(1)

    input_type = detect_input(input_path)
    if not input_type:
        print(f"Error: Unrecognized input format: {input_path}", file=sys.stderr)
        print("Supported: .unitypackage, Unreal project folders, .zip archives", file=sys.stderr)
        sys.exit(1)

    output_dir = args.output or os.path.splitext(input_path)[0] + "_extracted"

    if not args.quiet:
        print(f"rverter: {os.path.basename(input_path)} ({input_type})")
        print(f"Output:  {output_dir}")
        print()

    def progress(pct, msg):
        if not args.quiet:
            bar = "#" * int(pct * 30) + "-" * (30 - int(pct * 30))
            print(f"\r  [{bar}] {int(pct*100):3d}% {msg:<50s}", end="", flush=True)
            if pct >= 1.0:
                print()

    results = extract(input_path, output_dir, progress=progress)

    if args.json:
        print(json.dumps(results, indent=2))
    elif not args.quiet:
        print()
        print("Results:")
        for key, val in results.items():
            if isinstance(val, int) and val > 0:
                print(f"  {key}: {val}")
        print(f"\nOutput: {output_dir}")


if __name__ == "__main__":
    main()
