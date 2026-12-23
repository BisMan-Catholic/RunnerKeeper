# Draws Runner Keeper's app icon: python3 Design/make-icon.py Resources/Assets.xcassets/AppIcon.appiconset
# (needs Pillow). Writes every Mac size, Contents.json, and AppIcon.png for the README.
import sys, json, os
from PIL import Image, ImageDraw
out = sys.argv[1]
S = 1024
img = Image.new("RGBA", (S, S), (0,0,0,0))
# macOS icon grid: 824px rounded square centered
inset = 100; size = S - 2*inset; r = 185
grad = Image.new("RGBA", (S, S))
gd = ImageDraw.Draw(grad)
top, bot = (0x2A,0x4B,0xA8), (0x0E,0x1F,0x55)
for y in range(S):
    t = y / S
    gd.line([(0,y),(S,y)], fill=tuple(int(top[i]+(bot[i]-top[i])*t) for i in range(3))+(255,))
mask = Image.new("L", (S, S), 0)
ImageDraw.Draw(mask).rounded_rectangle([inset, inset, inset+size, inset+size], r, fill=255)
img.paste(grad, (0,0), mask)
d = ImageDraw.Draw(img)
# three server units
w, h, gap = 520, 120, 40
x0 = (S - w)//2; y0 = 300
for i in range(3):
    y = y0 + i*(h+gap)
    d.rounded_rectangle([x0, y, x0+w, y+h], 28, fill=(255,255,255,235))
    for k in range(3):
        d.rounded_rectangle([x0+40+k*44, y+42, x0+64+k*44, y+h-42], 8, fill=(0x2A,0x4B,0xA8,255))
    color = (0x34,0xC7,0x59,255)
    cx, cy = x0+w-70, y+h//2
    d.ellipse([cx-22, cy-22, cx+22, cy+22], fill=color)
os.makedirs(out, exist_ok=True)
img.save(os.path.join(os.path.dirname(os.path.abspath(__file__)), "AppIcon.png"))
images = []
for pt in (16, 32, 128, 256, 512):
    for scale in (1, 2):
        px = pt*scale
        name = f"icon_{pt}x{pt}{'@2x' if scale==2 else ''}.png"
        img.resize((px, px), Image.LANCZOS).save(os.path.join(out, name))
        images.append({"idiom":"mac","scale":f"{scale}x","size":f"{pt}x{pt}","filename":name})
json.dump({"images":images,"info":{"author":"xcode","version":1}}, open(os.path.join(out,"Contents.json"),"w"), indent=2)
