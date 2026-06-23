#!/usr/bin/env python3
"""
Render the REAL PoC run logs into PNG "screenshots".

Run automatically by run-poc.sh (if python3 + Pillow are available), or manually:

    python3 render_results.py logs/

Outputs:
    logs/img/00-summary.png            - results table (all steps)
    logs/img/NN-<label>-terminal.png   - terminal-style capture per step
"""
import sys, os, json, glob

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:
    print("Pillow not installed: pip3 install pillow")
    sys.exit(1)


def load_font(paths, size):
    for p in paths:
        try:
            return ImageFont.truetype(p, size)
        except Exception:
            continue
    return ImageFont.load_default()


MONO = ["/System/Library/Fonts/Menlo.ttc", "/System/Library/Fonts/Monaco.ttf",
        "/Library/Fonts/Menlo.ttc",
        "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
        "C:/Windows/Fonts/consola.ttf"]
SANS = ["/System/Library/Fonts/Supplemental/Arial.ttf", "/Library/Fonts/Arial.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
        "C:/Windows/Fonts/arial.ttf"]
SANSB = ["/System/Library/Fonts/Supplemental/Arial Bold.ttf",
         "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
         "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf",
         "C:/Windows/Fonts/arialbd.ttf"]

# terminal palette
BG = (13, 17, 23); FG = (220, 226, 234); GREEN = (63, 185, 80)
RED = (248, 81, 73); YEL = (210, 153, 34); BLUE = (88, 166, 255); MUT = (139, 148, 158)


def render_terminal(title, lines, out):
    fmono = load_font(MONO, 19)
    fb = load_font(MONO, 19)
    pad = 24
    line_h = 26
    width = 1180
    height = pad * 2 + 46 + line_h * (len(lines) + 1)
    img = Image.new("RGB", (width, max(height, 200)), BG)
    d = ImageDraw.Draw(img)
    # window chrome
    d.rectangle((0, 0, width, 38), fill=(33, 38, 45))
    for i, col in enumerate([(255, 95, 86), (255, 189, 46), (39, 201, 63)]):
        d.ellipse((16 + i * 22, 12, 30 + i * 22, 26), fill=col)
    d.text((width / 2 - len(title) * 5, 11), title, font=load_font(SANS, 17), fill=MUT)
    y = 46 + pad
    for ln in lines:
        color = FG
        low = ln.lower()
        if "✓" in ln or "pass" in low or "= 200" in ln or "200(key)=200" in ln:
            color = GREEN
        if "✗" in ln or "fail" in low or "error" in low:
            color = RED
        if ln.startswith("$") or ln.startswith("#"):
            color = BLUE
        if ln.startswith("==="):
            color = YEL
        d.text((pad, y), ln[:118], font=fmono, fill=color)
        y += line_h
    img.save(out)


def tail(path, n=14):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return [l.rstrip("\n") for l in f.readlines()][-n:]
    except Exception:
        return []


def render_summary(steps, out):
    fb = load_font(SANSB, 22)
    fh = load_font(SANSB, 17)
    fr = load_font(SANS, 16)
    fmono = load_font(MONO, 14)
    cols = ["Step", "kong version", "Migrations", "Entities survived", "Traffic", "Result"]
    w = [140, 130, 165, 300, 330, 100]
    width = sum(w) + 40
    rowh = 46
    height = 120 + rowh * (len(steps) + 1)
    img = Image.new("RGB", (width, height), (255, 255, 255))
    d = ImageDraw.Draw(img)
    d.text((20, 22), "Kong Upgrade PoC — Results", font=fb, fill=(20, 30, 45))
    d.text((20, 56), "3.4.2 -> 3.5.0 -> 3.6.1 -> 3.7.1 -> 3.8.0 -> 3.9.2-patch",
           font=load_font(MONO, 15), fill=(91, 107, 128))
    x0, y0 = 20, 92
    # header
    x = x0
    d.rectangle((x0, y0, x0 + sum(w), y0 + rowh), fill=(31, 111, 235))
    for i, c in enumerate(cols):
        d.text((x + 10, y0 + 13), c, font=fh, fill=(255, 255, 255)); x += w[i]
    # rows
    for ri, s in enumerate(steps):
        y = y0 + rowh * (ri + 1)
        bg = (242, 246, 251) if ri % 2 else (255, 255, 255)
        d.rectangle((x0, y, x0 + sum(w), y + rowh), fill=bg)
        vals = [s.get("label", ""), s.get("version", ""), s.get("migrations", ""),
                s.get("entities", ""), s.get("traffic", ""), s.get("status", "")]
        x = x0
        for i, v in enumerate(vals):
            col = (27, 36, 48)
            font = fmono if i in (1, 3, 4) else fr
            if i == 5:
                col = GREEN if v == "PASS" else RED
                font = fh
            d.text((x + 10, y + 14), str(v)[:46], font=font, fill=col); x += w[i]
    # grid
    d.rectangle((x0, y0, x0 + sum(w), y0 + rowh * (len(steps) + 1)), outline=(201, 209, 217))
    img.save(out)


def main():
    logdir = sys.argv[1] if len(sys.argv) > 1 else "logs"
    imgdir = os.path.join(logdir, "img")
    os.makedirs(imgdir, exist_ok=True)

    # summary
    rj = os.path.join(logdir, "results.json")
    if os.path.exists(rj):
        with open(rj) as f:
            data = json.load(f)
        steps = data.get("steps", [])
        if steps:
            render_summary(steps, os.path.join(imgdir, "00-summary.png"))
            print("wrote 00-summary.png")

    # per-step terminals from *-validate.log (+ tail of finish log)
    for vlog in sorted(glob.glob(os.path.join(logdir, "*-validate.log"))):
        base = os.path.basename(vlog).replace("-validate.log", "")
        lines = []
        vt = tail(vlog, 8)
        lines += vt
        finish = os.path.join(logdir, base + "-finish.log")
        if os.path.exists(finish):
            lines.append("")
            lines.append("$ kong migrations finish   (tail)")
            lines += tail(finish, 8)
        render_terminal("poc-kong — " + base, lines, os.path.join(imgdir, base + "-terminal.png"))
        print("wrote", base + "-terminal.png")

    print("Done. PNGs in", imgdir)


if __name__ == "__main__":
    main()
