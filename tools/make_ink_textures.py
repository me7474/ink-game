"""Generates original, seamlessly tiling textures for the "Ink" MaterialVariant.

  assets/textures/ink_normal.png     tangent-space normal map, OpenGL format
                                     (what Roblox expects): gentle liquid ripples
  assets/textures/ink_roughness.png  grayscale roughness: mostly very smooth,
                                     with faint variation so reflections shimmer

Usage: python3 tools/make_ink_textures.py [size] [seed]   (needs numpy + Pillow)
"""
import sys
import numpy as np
from PIL import Image

size = int(sys.argv[1]) if len(sys.argv) > 1 else 512
seed = int(sys.argv[2]) if len(sys.argv) > 2 else 7
rng = np.random.default_rng(seed)

def band_noise(low, high, power=1.0):
    """Tileable noise: random spectrum kept between two frequencies (cycles per tile)."""
    spectrum = rng.normal(size=(size, size)) + 1j * rng.normal(size=(size, size))
    fy = np.fft.fftfreq(size)[:, None] * size
    fx = np.fft.fftfreq(size)[None, :] * size
    f = np.sqrt(fx * fx + fy * fy)
    mask = np.clip((f - low) / max(1, low * 0.5), 0, 1) * np.clip((high - f) / max(1, high * 0.3), 0, 1)
    with np.errstate(divide="ignore"):
        weight = np.where(f > 0, f ** -power, 0)
    field = np.real(np.fft.ifft2(spectrum * mask * weight))
    return field / np.abs(field).max()

# Height: broad soft swells + finer ripples. FFT noise tiles by construction.
height = 0.85 * band_noise(1.5, 5, 1.5) + 0.15 * band_noise(6, 12, 1.0)
# Soften the peaks so it reads as liquid rather than rock.
height = np.tanh(height * 1.5)

strength = 9.0  # bump strength; raise for deeper ripples
dx = (np.roll(height, -1, 1) - np.roll(height, 1, 1)) * 0.5 * strength
drow = (np.roll(height, -1, 0) - np.roll(height, 1, 0)) * 0.5 * strength
# Image x -> red (right). OpenGL: green = toward the top of the image, and
# image rows grow downward, so the "up" slope is -drow.
nx, ny, nz = -dx, drow, np.ones_like(dx)
length = np.sqrt(nx * nx + ny * ny + nz * nz)
normal = np.stack([nx, ny, nz], -1) / length[..., None]
# Roblox maps byte 0..255 to -1..1.016 so that 127 is exactly 0.
rgb = np.clip(np.round(normal * 127 + 127), 0, 255).astype(np.uint8)
Image.fromarray(rgb, "RGB").save("assets/textures/ink_normal.png")

rough = 0.10 + 0.08 * (band_noise(4, 14, 1.0) * 0.5 + 0.5)
Image.fromarray(np.clip(rough * 255, 0, 255).astype(np.uint8), "L").save("assets/textures/ink_roughness.png")
print(f"wrote assets/textures/ink_normal.png and ink_roughness.png ({size}x{size})")
