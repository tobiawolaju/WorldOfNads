#!/usr/bin/env python3
"""Generate rough placeholder WAV SFX for the audio system.

These are functional wiring placeholders, not polished game assets.
Replace with Bfxr/jsfxr/rFXGen exports for final quality.
"""
from __future__ import annotations

import math
import os
import random
import struct
import wave

SR = 44100
ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "assets", "audio"))


def clamp(x: float, lo: float = -1.0, hi: float = 1.0) -> float:
    return lo if x < lo else hi if x > hi else x


def env(t: float, length: float, attack: float = 0.005, decay: float = 0.08) -> float:
    if t < 0 or t > length:
        return 0.0
    a = min(1.0, t / max(1e-5, attack))
    d = min(1.0, max(0.0, (length - t) / max(1e-5, decay)))
    return a * d


def tone(freq: float, t: float, shape: str = "sine") -> float:
    ph = t * freq
    s = math.sin(2 * math.pi * ph)
    if shape == "square":
        return 1.0 if s >= 0 else -1.0
    if shape == "triangle":
        return 2.0 * abs(2.0 * (ph - math.floor(ph + 0.5))) - 1.0
    if shape == "saw":
        return 2.0 * (ph - math.floor(ph + 0.5))
    return s


def noise(seed: int, i: int) -> float:
    # deterministic pseudo-noise
    x = (i * 1103515245 + seed * 12345 + 0x9E3779B9) & 0x7FFFFFFF
    return (x / 0x3FFFFFFF) - 1.0


def synth(length: float, fn) -> list[float]:
    n = int(SR * length)
    out = []
    for i in range(n):
        t = i / SR
        out.append(clamp(float(fn(t, i))))
    return out


def normalize(samples: list[float], peak: float = 0.9) -> list[float]:
    m = max((abs(s) for s in samples), default=1.0)
    if m < 1e-9:
        return samples
    g = peak / m
    return [clamp(s * g) for s in samples]


def write_wav(rel_path: str, samples: list[float]) -> None:
    path = os.path.join(ROOT, rel_path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    samples = normalize(samples)
    with wave.open(path, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(SR)
        frames = bytearray()
        for s in samples:
            frames += struct.pack("<h", int(clamp(s) * 32767))
        wf.writeframes(frames)
    print("wrote", os.path.relpath(path, os.path.join(ROOT, "..", "..")))


def make_ui_click():
    return synth(0.08, lambda t, i: tone(900 - t * 5000, t, "square") * env(t, 0.08, 0.001, 0.04) * 0.6)


def make_ui_confirm():
    return synth(0.18, lambda t, i: (tone(660, t) + tone(880, t) * (1 if t > 0.06 else 0)) * env(t, 0.18, 0.002, 0.08) * 0.4)


def make_ui_cancel():
    return synth(0.16, lambda t, i: tone(440 - t * 900, t, "triangle") * env(t, 0.16, 0.002, 0.08) * 0.5)


def make_countdown_tick():
    return synth(0.09, lambda t, i: tone(1200, t, "square") * env(t, 0.09, 0.001, 0.03) * 0.4)


def make_countdown_go():
    return synth(0.22, lambda t, i: (tone(880, t) + tone(1320, t)) * env(t, 0.22, 0.001, 0.1) * 0.3)


def make_jump():
    # short "grunt" attempt sound
    def f(t, i):
        e = env(t, 0.22, 0.01, 0.12)
        body = tone(120 - t * 40, t, "triangle") * 0.55
        chest = tone(180 - t * 60, t, "square") * 0.2
        breath = noise(12, i) * 0.18 * env(t, 0.22, 0.02, 0.1)
        return (body + chest + breath) * e
    return synth(0.22, f)


def make_land():
    return synth(0.14, lambda t, i: (noise(1, i) * 0.8 + tone(90 - t * 120, t, "sine") * 0.5) * env(t, 0.14, 0.001, 0.08))


def make_footstep(variant: int = 1):
    rng = random.Random(variant)
    base = 70 + rng.randint(-10, 15)
    dur = 0.11 + rng.random() * 0.04
    seed = 20 + variant
    return synth(dur, lambda t, i: (noise(seed, i) * 0.75 + tone(base - t * 120, t, "sine") * 0.35) * env(t, dur, 0.001, 0.06))


def make_slide():
    return synth(0.28, lambda t, i: (noise(2, i) * 0.55 + tone(140 - t * 60, t, "saw") * 0.15) * env(t, 0.28, 0.01, 0.12))


def make_hurt():
    return synth(0.2, lambda t, i: (noise(3, i) * 0.4 + tone(180 - t * 220, t, "square") * 0.5) * env(t, 0.2, 0.001, 0.09))


def make_death():
    return synth(0.5, lambda t, i: (noise(4, i) * 0.3 + tone(220 - t * 180, t, "saw") * 0.35 + tone(110 - t * 80, t, "sine") * 0.3) * env(t, 0.5, 0.005, 0.25))


def make_pistol():
    return synth(0.22, lambda t, i: (noise(5, i) * 0.8 * env(t, 0.22, 0.001, 0.05) + tone(160 - t * 300, t, "triangle") * env(t, 0.22, 0.001, 0.12)))


def make_ak():
    return synth(0.18, lambda t, i: (noise(6, i) * 0.85 * env(t, 0.18, 0.001, 0.04) + tone(120 - t * 220, t, "square") * 0.25 * env(t, 0.18, 0.001, 0.08)))


def make_rpg_fire():
    return synth(0.45, lambda t, i: (noise(7, i) * 0.35 * env(t, 0.45, 0.02, 0.2) + tone(90 + t * 120, t, "saw") * 0.35 * env(t, 0.45, 0.01, 0.25)))


def make_rpg_explode():
    return synth(0.7, lambda t, i: (noise(8, i) * (0.9 * env(t, 0.7, 0.001, 0.35)) + tone(60 - t * 30, t, "sine") * 0.5 * env(t, 0.7, 0.001, 0.5)))


def make_knife():
    return synth(0.16, lambda t, i: (noise(9, i) * 0.25 + tone(700 - t * 1200, t, "saw") * 0.5) * env(t, 0.16, 0.002, 0.06))


def make_hit_marker():
    return synth(0.07, lambda t, i: (tone(1700, t, "square") + tone(2200, t, "square") * 0.5) * env(t, 0.07, 0.001, 0.03) * 0.3)


def make_pickup():
    return synth(0.2, lambda t, i: (tone(520 + t * 900, t, "sine") + tone(780 + t * 1200, t, "triangle") * 0.4) * env(t, 0.2, 0.002, 0.08) * 0.35)


def make_powerup():
    return synth(0.35, lambda t, i: (tone(440 + t * 700, t, "sine") + tone(660 + t * 900, t, "sine") * 0.5 + tone(880 + t * 1100, t, "triangle") * 0.2) * env(t, 0.35, 0.005, 0.15) * 0.35)


def make_smog_drop():
    return synth(0.4, lambda t, i: (noise(10, i) * 0.45 * env(t, 0.4, 0.03, 0.25) + tone(180 - t * 80, t, "triangle") * 0.25 * env(t, 0.4, 0.02, 0.2)))


def make_fall_loop():
    # simple wind-like loop; Godot can loop the WAV
    return synth(1.2, lambda t, i: (noise(30, i) * 0.35 + noise(31, i + 200) * 0.2 + tone(120 + math.sin(t * 3.0) * 20, t, "sine") * 0.08) * 0.8)


def make_match_end():
    return synth(0.6, lambda t, i: (tone(330 - t * 60, t, "sine") + tone(220 - t * 40, t, "triangle") * 0.6) * env(t, 0.6, 0.01, 0.35) * 0.4)


def main():
    random.seed(0)
    outputs = {
        "sfx/ui/click.wav": make_ui_click(),
        "sfx/ui/confirm.wav": make_ui_confirm(),
        "sfx/ui/cancel.wav": make_ui_cancel(),
        "sfx/ui/countdown_tick.wav": make_countdown_tick(),
        "sfx/ui/countdown_go.wav": make_countdown_go(),
        "sfx/player/jump.wav": make_jump(),
        "sfx/player/land.wav": make_land(),
        "sfx/player/footstep_01.wav": make_footstep(1),
        "sfx/player/footstep_02.wav": make_footstep(2),
        "sfx/player/footstep_03.wav": make_footstep(3),
        "sfx/player/footstep_04.wav": make_footstep(4),
        "sfx/player/slide.wav": make_slide(),
        "sfx/player/hurt.wav": make_hurt(),
        "sfx/player/death.wav": make_death(),
        "sfx/combat/pistol_fire.wav": make_pistol(),
        "sfx/combat/ak_fire.wav": make_ak(),
        "sfx/combat/rpg_fire.wav": make_rpg_fire(),
        "sfx/combat/rpg_explode.wav": make_rpg_explode(),
        "sfx/combat/knife_swing.wav": make_knife(),
        "sfx/combat/hit_marker.wav": make_hit_marker(),
        "sfx/pickup/pickup_collect.wav": make_pickup(),
        "sfx/pickup/powerup_activate.wav": make_powerup(),
        "sfx/pickup/smog_drop.wav": make_smog_drop(),
        "sfx/world/match_end.wav": make_match_end(),
    }
    for rel, samples in outputs.items():
        write_wav(rel, samples)


if __name__ == "__main__":
    main()
