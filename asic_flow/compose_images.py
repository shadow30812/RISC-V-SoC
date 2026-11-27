#!/usr/bin/env python3
"""compose_images.py -- shrink the pictures layout_images.tcl saved.

    python3 asic_flow/compose_images.py

Writes, in asic_flow/img/:
  dies_to_scale.png   the four dies side by side at one scale (FIFO, Kalman, FFT, core),
                      bottom-aligned, sized from die_um in each design's pnr/summary.txt
  fifo_layout.png, fifo_closeup.png   reduced to 640 pixels and 128 colours
and deletes the full-size <design>_layout.png of the three large designs (2 MB each).
"""
import os
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
IMG = os.path.join(HERE, 'img')
ORDER = ['fifo', 'kf', 'fft', 'rv32']
PX_PER_UM = 400 / 1650.0          # the largest die (the core, 1649 um) becomes 400 pixels
GAP = 16


def die_um(d):
    for line in open(os.path.join(HERE, 'runs', d, 'pnr', 'summary.txt')):
        if line.startswith('die_um'):
            return float(line.split()[1])
    raise SystemExit(f'no die_um for {d}')


def small(im, width):
    im = im.convert('RGB')
    im = im.resize((width, round(im.height * width / im.width)), Image.LANCZOS)
    return im.quantize(128)


tiles = []
for d in ORDER:
    path = os.path.join(IMG, f'{d}_layout.png')
    w = max(8, round(die_um(d) * PX_PER_UM))
    tiles.append(Image.open(path).convert('RGB').resize((w, w), Image.LANCZOS))
H = max(t.height for t in tiles)
W = sum(t.width for t in tiles) + GAP * (len(tiles) + 1)
canvas = Image.new('RGB', (W, H + 2 * GAP), (0, 0, 0))
x = GAP
for t in tiles:
    canvas.paste(t, (x, GAP + H - t.height))
    x += t.width + GAP
canvas.quantize(128).save(os.path.join(IMG, 'dies_to_scale.png'), optimize=True)

for name in ('fifo_layout', 'fifo_closeup'):
    p = os.path.join(IMG, f'{name}.png')
    small(Image.open(p), 640).save(p, optimize=True)
for d in ('kf', 'fft', 'rv32'):
    os.remove(os.path.join(IMG, f'{d}_layout.png'))
print('\n'.join(f'{f} {os.path.getsize(os.path.join(IMG, f))}' for f in sorted(os.listdir(IMG))))
