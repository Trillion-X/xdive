#!/usr/bin/env python3
"""Generate xdive's macOS AppIcon.icns from the canonical WebGL2 3D HeroMetallicX sculpture.

Apple macOS icon grid: 824x824 squircle (radius 185) centered on a 1024x1024
transparent canvas so the Dock sizes xdive identically to native macOS apps.

Usage:
  python3 app/scripts/make_icon.py [output.icns]
"""
import base64
import glob
import math
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parents[2]
OUT_ICNS = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "app/Resources/AppIcon.icns"
HERO_TSX = Path("/Users/brianakhtar/dev/goxdive-com/src/components/HeroMetallicX.tsx")

CANVAS, TILE, RADIUS = 1024, 824, 185
OFF = (CANVAS - TILE) // 2


def render_3d_sculpture(out_png: Path) -> None:
    from playwright.sync_api import sync_playwright

    tsx = HERO_TSX.read_text(encoding="utf-8")
    vs = re.search(r"const VERTEX_SHADER = `([\s\S]*?)`;", tsx).group(1)
    fs = re.search(r"const FRAGMENT_SHADER = `([\s\S]*?)`;", tsx).group(1)
    fs_clean = (
        fs.replace("return renderFloorShadow(ro, rd, uv);", "return vec4(0.0);")
        .replace("const float FOCAL = 4.08 / CANVAS_BLEED;", "const float FOCAL = 3.25;")
        .replace("vec3 lookAt = vec3(0.0, -0.07, 0.0);", "vec3 lookAt = vec3(0.0, 0.0, 0.0);")
    )

    html = f"""<!doctype html>
<html><head><style>
html,body{{margin:0;padding:0;background:transparent;overflow:hidden;}}
canvas{{display:block;width:2048px;height:2048px;}}
</style></head><body>
<canvas id="c" width="2048" height="2048"></canvas>
<script>
const vsSrc = {vs!r};
const fsSrc = {fs_clean!r};
const canvas = document.getElementById('c');
const gl = canvas.getContext('webgl2', {{alpha:true, antialias:false, premultipliedAlpha:true, preserveDrawingBuffer:true}});
function comp(t, s) {{
  const sh = gl.createShader(t);
  gl.shaderSource(sh, s); gl.compileShader(sh);
  if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(sh));
  return sh;
}}
const prog = gl.createProgram();
gl.attachShader(prog, comp(gl.VERTEX_SHADER, vsSrc));
gl.attachShader(prog, comp(gl.FRAGMENT_SHADER, fsSrc));
gl.linkProgram(prog);
gl.useProgram(prog);
gl.bindVertexArray(gl.createVertexArray());
gl.uniform1f(gl.getUniformLocation(prog, 'uAspect'), 1.0);
gl.uniform1i(gl.getUniformLocation(prog, 'uPass'), 0);
gl.uniform1f(gl.getUniformLocation(prog, 'uYaw'), 0.34);
gl.uniform1f(gl.getUniformLocation(prog, 'uPitch'), 0.16);
gl.uniform1f(gl.getUniformLocation(prog, 'uFloatY'), 0.0);
gl.uniform1f(gl.getUniformLocation(prog, 'uUpperTwist'), 0.0);
gl.uniform1f(gl.getUniformLocation(prog, 'uLowerTwist'), 0.0);
gl.uniform1f(gl.getUniformLocation(prog, 'uUpperSep'), 0.0);
gl.uniform1f(gl.getUniformLocation(prog, 'uLowerSep'), 0.0);
gl.viewport(0, 0, 2048, 2048);
gl.clearColor(0, 0, 0, 0);
gl.clear(gl.COLOR_BUFFER_BIT);
gl.drawArrays(gl.TRIANGLES, 0, 3);
gl.finish();
window.__png = canvas.toDataURL('image/png');
</script></body></html>
"""

    chromes = sorted(
        glob.glob(
            os.path.expanduser(
                "~/Library/Caches/ms-playwright/chromium-*/chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"
            )
        )
    )
    launch_kwargs = {"headless": True, "args": ["--enable-webgl", "--ignore-gpu-blocklist"]}
    if chromes:
        launch_kwargs["executable_path"] = chromes[-1]

    with tempfile.TemporaryDirectory() as td:
        html_path = Path(td) / "render.html"
        html_path.write_text(html, encoding="utf-8")
        with sync_playwright() as p:
            browser = p.chromium.launch(**launch_kwargs)
            page = browser.new_page(viewport={"width": 2048, "height": 2048})
            page.goto(html_path.as_uri())
            data_url = page.evaluate("window.__png")
            out_png.write_bytes(base64.b64decode(data_url.split(",", 1)[1]))
            browser.close()


def compose_macos_icon(raw_png: Path) -> Image.Image:
    mask_hi = Image.new("L", (TILE * 4, TILE * 4), 0)
    ImageDraw.Draw(mask_hi).rounded_rectangle(
        (0, 0, TILE * 4 - 1, TILE * 4 - 1), RADIUS * 4, fill=255
    )
    mask = mask_hi.resize((TILE, TILE), Image.LANCZOS)

    tile = Image.new("RGBA", (TILE, TILE), (12, 14, 20, 255))
    px = tile.load()
    for y in range(TILE):
        ny = y / (TILE - 1)
        for x in range(TILE):
            nx = x / (TILE - 1)
            dx, dy = nx - 0.28, ny - 0.18
            bloom = math.exp(-(dx * dx + dy * dy) * 3.2)
            dx2, dy2 = nx - 0.78, ny - 0.84
            cool = math.exp(-(dx2 * dx2 + dy2 * dy2) * 3.8)
            r = int(min(255, 11 + 26 * bloom + 5 * (1 - ny) + 5 * cool))
            g = int(min(255, 13 + 30 * bloom + 7 * (1 - ny) + 8 * cool))
            b = int(min(255, 19 + 40 * bloom + 11 * (1 - ny) + 18 * cool))
            px[x, y] = (r, g, b, 255)

    raw = Image.open(raw_png).convert("RGBA")
    cropped = raw.crop(raw.getbbox())
    cw, ch = cropped.size
    scale = int(TILE * 0.66) / max(cw, ch)
    nw, nh = int(round(cw * scale)), int(round(ch * scale))
    sculpt = cropped.resize((nw, nh), Image.LANCZOS)

    alpha = sculpt.split()[3]
    shadow = Image.new("RGBA", (TILE, TILE), (0, 0, 0, 0))
    shadow.paste(
        Image.new("RGBA", (nw, nh), (0, 0, 0, 215)),
        ((TILE - nw) // 2 + 10, (TILE - nh) // 2 + 28),
        alpha,
    )
    tile = Image.alpha_composite(tile, shadow.filter(ImageFilter.GaussianBlur(28)))

    fg = Image.new("RGBA", (TILE, TILE), (0, 0, 0, 0))
    fg.paste(sculpt, ((TILE - nw) // 2 - 4, (TILE - nh) // 2 - 2), sculpt)
    tile = Image.alpha_composite(tile, fg)

    rim_hi = Image.new("RGBA", (TILE * 2, TILE * 2), (0, 0, 0, 0))
    ImageDraw.Draw(rim_hi).rounded_rectangle(
        (3, 3, TILE * 2 - 4, TILE * 2 - 4), RADIUS * 2, outline=(255, 255, 255, 65), width=5
    )
    tile = Image.alpha_composite(tile, rim_hi.resize((TILE, TILE), Image.LANCZOS))
    tile.putalpha(mask)

    canvas = Image.new("RGBA", (CANVAS, CANVAS), (0, 0, 0, 0))
    outer = Image.new("RGBA", (CANVAS, CANVAS), (0, 0, 0, 0))
    outer.paste(Image.new("RGBA", (TILE, TILE), (0, 0, 0, 110)), (OFF, OFF + 18), mask)
    canvas = Image.alpha_composite(canvas, outer.filter(ImageFilter.GaussianBlur(22)))
    canvas.paste(tile, (OFF, OFF), tile)
    return canvas


def main() -> None:
    with tempfile.TemporaryDirectory() as td:
        raw_png = Path(td) / "raw_3d.png"
        render_3d_sculpture(raw_png)
        icon = compose_macos_icon(raw_png)
        iconset = Path(td) / "AppIcon.iconset"
        iconset.mkdir()
        for size in (16, 32, 128, 256, 512):
            icon.resize((size, size), Image.LANCZOS).save(iconset / f"icon_{size}x{size}.png")
            icon.resize((size * 2, size * 2), Image.LANCZOS).save(
                iconset / f"icon_{size}x{size}@2x.png"
            )
        OUT_ICNS.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o", str(OUT_ICNS)], check=True)
        print(f"wrote {OUT_ICNS}")


if __name__ == "__main__":
    main()
