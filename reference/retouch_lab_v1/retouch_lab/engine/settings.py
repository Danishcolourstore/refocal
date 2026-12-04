"""Retouch controls. Every slider is 0-100 and works like the opacity of a
retouch layer in Photoshop: the engine builds each correction once, the slider
only decides how much of it is mixed in.

All sizes inside the engine are in units of IOD (inter-ocular distance: the
distance between the two pupils, in pixels). That way a 12 MP headshot and a
61 MP group shot get the same look.
"""
from __future__ import annotations

import json
from dataclasses import asdict, dataclass, field, fields

LAYERS = ("blemish", "blemish_ai", "ai_skin", "even_tone", "even_colour", "dodge_burn", "smoothing", "texture",
          "under_eye", "shine", "teeth", "eyes", "neck_match")


@dataclass
class Settings:
    global_intensity: float = 100
    blemish: float = 85
    even_tone: float = 45
    even_colour: float = 35
    dodge_burn: float = 35
    smoothing: float = 20
    texture: float = 50          # 50 = original texture, 0 = softer, 100 = 1.5x crisper
    under_eye: float = 35
    shine: float = 30
    ai_skin: float = 60
    teeth: float = 30
    eyes: float = 25
    neck_match: float = 40
    use_ai: bool = True
    keep_moles: bool = True
    heals: list = field(default_factory=list)      # manual heal brush: [x, y, r] in full-res pixels
    protects: list = field(default_factory=list)   # manual protect brush: [x, y, r]

    def copy(self) -> "Settings":
        d = asdict(self)
        return Settings(**d)

    def weight(self, layer: str) -> float:
        """Opacity of a layer, 0..1 (texture: -1..+1 around the original)."""
        if layer == "texture":
            return (self.texture - 50.0) / 50.0
        if layer == "blemish_ai":
            return float(self.blemish) / 100.0 if self.use_ai else 0.0
        if layer == "ai_skin":
            return float(self.ai_skin) / 100.0 if self.use_ai else 0.0
        return float(getattr(self, layer)) / 100.0

    def to_json(self) -> str:
        return json.dumps(asdict(self), indent=2)

    @classmethod
    def from_json(cls, text: str) -> "Settings":
        data = json.loads(text)
        names = {f.name for f in fields(cls)}
        return cls(**{k: v for k, v in data.items() if k in names})


PRESETS = {
    "Natural": Settings(),
    "Pro": Settings(blemish=100, ai_skin=85, even_tone=60, even_colour=50, dodge_burn=55, smoothing=30,
                    texture=50, under_eye=75, shine=50, teeth=50, eyes=40, neck_match=60),
    "Soft": Settings(blemish=95, ai_skin=75, even_tone=60, even_colour=45, dodge_burn=50, smoothing=40, texture=45,
                     under_eye=55, shine=40, teeth=35, eyes=30, neck_match=50),
    "Light touch": Settings(blemish=70, ai_skin=35, even_tone=25, even_colour=20, dodge_burn=20, smoothing=0,
                            texture=50, under_eye=25, shine=20, teeth=15, eyes=10, neck_match=25),
}


# --- Engine constants (multiples of IOD) -----------------------------------
PORE_SIGMA = 0.0030       # finest texture band: pores, fine hair, grain
FINE_SIGMA = 0.0110       # "smoothing" band: rough micro-texture, tiny bumps
BLOTCH_SIGMA = 0.0800     # "even tone" band: blotches, uneven patches
COLOUR_SIGMA = 0.1500     # local reference colour for even-colour
SPOT_SMALL = 0.0025       # blemish detection band-pass (small)
SPOT_LARGE = 0.0350       # blemish detection band-pass (large)
SPOT_MIN_R = 0.0040       # smallest blemish radius
SPOT_MAX_R = 0.0450       # largest blemish radius
SHINE_SIGMA = 0.0200
UNDER_EYE_DEPTH = 0.34    # how far below the lower lid the crescent reaches
