"""Count dispatches only in a disposable staged atlas package."""
from pathlib import Path
import sys


def instrument(stage: Path):
    enc_path = stage / "vendor/gekko/atlas/atlas.odin"
    if enc_path.resolve() != enc_path or enc_path.samefile(Path(__file__).resolve().parents[2] / "atlas/atlas.odin"):
        raise ValueError("Expected a private staged copy")
    src = enc_path.read_text().replace('import gpu ', 'import "core:fmt"\nimport gpu ', 1)
    header = """
@(private = "file")
diag_draw_calls: u64
@(private = "file")
diag_vertex_bytes: u64
@(private = "file")
diag_tex_binds: u64
@(private = "file")
diag_scissor_calls: u64

@(fini)
diag_report_atlas_calls :: proc "contextless" () {
	context = runtime.default_context()
	fmt.printf(
		"DIAG_ATLAS\\tdraw_calls=%d\\tvertex_bytes=%d\\ttex_binds=%d\\tscissor_calls=%d\\n",
		diag_draw_calls,
		diag_vertex_bytes,
		diag_tex_binds,
		diag_scissor_calls,
	)
}
"""
    if 'import "base:runtime"' not in src:
        src = src.replace(
            'import "core:fmt"\n',
            'import "base:runtime"\nimport "core:fmt"\n',
            1,
        )
    # Count exact Metal API calls inside flush (and scissor sets there).
    lines = src.splitlines(keepends=True)
    out_lines: list[str] = []
    in_flush = False
    for line in lines:
        if line.startswith("flush :: proc("):
            in_flush = True
        elif in_flush and line.startswith("}\n"):
            in_flush = False
        out_lines.append(line)
        if in_flush:
            stripped = line.strip()
            indent = line[: len(line) - len(line.lstrip())]
            if stripped.startswith("enc->setVertexBytes("):
                out_lines.append(f"{indent}diag_vertex_bytes += u64(n * size_of(Atlas_Constants))\n")
            elif stripped.startswith("enc->setFragmentTexture("):
                out_lines.append(f"{indent}diag_tex_binds += 1\n")
            elif stripped.startswith("set_scissor(r,"):
                out_lines.append(f"{indent}diag_scissor_calls += 1\n")
            elif stripped.startswith("enc->drawPrimitives("):
                out_lines.append(f"{indent}diag_draw_calls += 1\n")
    out_lines.append(header)
    for name in ("vertex_bytes", "tex_binds", "scissor_calls", "draw_calls"):
        if not any(f"diag_{name} +=" in line for line in out_lines):
            raise ValueError(f"Missing counter {name}")
    enc_path.write_text("".join(out_lines), encoding="utf-8")


if __name__ == "__main__":
    instrument(Path(sys.argv[1]).resolve())
