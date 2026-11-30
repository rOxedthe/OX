"""Draws launcher/assets/ox.ico (Valk palette: navy plate, ice-blue OX, crimson edge). Copyright (c) 2026 OX."""
import os
from PIL import Image, ImageDraw, ImageFont
S = 256
im = Image.new("RGBA", (S, S), (0, 0, 0, 0))
d = ImageDraw.Draw(im)
d.rounded_rectangle([8, 8, S - 8, S - 8], radius=52, fill=(8, 20, 32, 255), outline=(212, 34, 62, 255), width=10)
font = None
for name in ["bahnschrift.ttf", "segoeuib.ttf", "arialbd.ttf"]:
    try:
        font = ImageFont.truetype(os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "Fonts", name), 132)
        break
    except OSError:
        pass
try:
    font.set_variation_by_name("Bold")
except Exception:
    pass
box = d.textbbox((0, 0), "OX", font=font)
w, h = box[2] - box[0], box[3] - box[1]
d.text(((S - w) / 2 - box[0], (S - h) / 2 - box[1]), "OX", font=font, fill=(150, 225, 255, 255))
out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ox.ico")
im.save(out, sizes=[(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])
print("wrote", out)
