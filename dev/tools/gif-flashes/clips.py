#!/usr/bin/env python3
"""Measures how many harmless GIFs stand still because they flash (#142, client/flash).

    odin build dev/tools/gif-flashes -o:speed -out:build/gif-flashes/count
    python3 -I dev/tools/gif-flashes/clips.py clips DIR [KIND]
    python3 -I dev/tools/gif-flashes/clips.py together DIR
    python3 -I dev/tools/gif-flashes/clips.py texts
    python3 -I dev/tools/gif-flashes/clips.py gifs DIR
    python3 -I dev/tools/gif-flashes/clips.py bad

It makes clips of 2 to 3 seconds as somebody would make GIFs of them, at most 460 x 320 and a third
of them in 128 dithered colours, has them counted, and prints how many of each kind stop: by each
count alone and by all of them (main.odin). KIND is a part of a kind's name.

- `together` plays 2, 3 and 4 of them in one window, 60 sets of each, only of those that do not stop
  alone.
- `texts` are lines that scroll. They need no files.
- `gifs` plays the .gif files of a folder, or of the folders in it. These are other people's: run
  that in a container, or where nothing else is within reach.
- `bad` are patterns that a sender could make to keep the count busy, alone and four at once, with
  the time that a frame takes and how much of its bounds.

Nothing of what the clips are cut from is in the repository. DIR needs:

- y4m/NAME.y4m: the test clips in CIF size from https://media.xiph.org/video/derf/, those that are
  named in CIFS, and the trailer of Sintel in 480p from there as trailer.y4m.
- png/tos/SCENE_NN.png and png/bbb/SCENE_NN.png: 36 pictures one after the other, 12 or 13 a second,
  from any 20 scenes of Tears of Steel and 40 of Big Buck Bunny, whose frames are on
  https://media.xiph.org/.
- png/sintel/SCENE.yuv: 2 to 3 seconds each cut out of the 1280 x 545 y4m of Sintel from there, with
  the FRAME lines.
- png/kodak/*.png: the 24 photos of https://r0k.us/graphics/kodak/.

It needs numpy, Pillow and a font under /usr/share/fonts.
"""
import concurrent.futures
import glob
import json
import os
import random
import re
import resource
import struct
import subprocess
import sys
import tempfile

os.environ.setdefault("OMP_NUM_THREADS", "1")  # Each takes much address space.
import numpy as np
from PIL import Image, ImageDraw, ImageFont, ImageSequence

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../..")
COUNT = os.environ.get("GIF_FLASHES_COUNT", os.path.join(ROOT, "build/gif-flashes/count"))
JOBS = int(os.environ.get("GIF_FLASHES_JOBS", min(8, os.cpu_count() or 4)))
# Of each process, so that a mistake here does not take the computer down.
MEMORY_MAX = 2_000_000 * 1024
SECONDS_MAX = 120
# How long a picture is shown at least (PICTURE_PLAY_BEAT), in ms.
BEAT = 33
BOX = (460, 320)
# The gray behind every picture in the chat (ui.TRANSCRIPT_PICTURE_BACKGROUND).
BEHIND = (0x75, 0x75, 0x75, 255)
Image.MAX_IMAGE_PIXELS = 20_000_000
FOLDER = os.path.abspath(sys.argv[2]) if len(sys.argv) > 2 else ""

CIFS = {
    "talking heads": "akiyo bowing mother_daughter news pamphlet paris sign_irene silent students"
    " deadline",
    "hand-held": "foreman husky city crew harbour highway mad900",
    "sport and scenes": "bus coastguard stefan football soccer ice flower mobile tempete waterfall"
    " hall_monitor container bridge_close",
}
# The ones that the clips with cuts are made of.
CUT_CIFS = (
    "akiyo bus city coastguard crew flower football foreman harbour highway husky mobile news"
    " paris silent soccer stefan tempete waterfall"
)


# -- Films --


def rgb(luma, blue, red):
    height, width = luma.shape
    blue, red = (
        part.repeat(2, 0).repeat(2, 1)[:height, :width].astype(np.float32) - 128
        for part in (blue, red)
    )
    light = (luma.astype(np.float32) - 16) * 1.164
    colours = [light + 1.596 * red, light - 0.392 * blue - 0.813 * red, light + 2.017 * blue]
    return np.clip(np.stack(colours, -1) + 0.5, 0, 255).astype(np.uint8)


def fit(picture):
    """As the client's decoder makes it smaller, but never larger."""
    height, width = picture.shape[:2]
    scale = min(1, BOX[0] / width, BOX[1] / height)
    if scale == 1:
        return picture
    size = round(width * scale), round(height * scale)
    smaller = Image.fromarray(picture).resize(size, Image.Resampling.BICUBIC, reducing_gap=2.0)
    return np.asarray(smaller)


class Film:
    """A y4m file in 4:2:0, or the frames cut out of one."""

    def __init__(self, path, size=None):
        self.data = np.memmap(path, np.uint8, "r")
        self.begins = 0
        if size is None:
            head = bytes(self.data[:200]).split(b"\n")[0]
            size = int(re.search(rb"W(\d+)", head)[1]), int(re.search(rb"H(\d+)", head)[1])
            self.begins = len(head) + 1
        self.width, self.height = size
        self.half = (self.width + 1) // 2, (self.height + 1) // 2
        self.bytes = self.width * self.height + 2 * self.half[0] * self.half[1] + len(b"FRAME\n")
        self.count = (len(self.data) - self.begins) // self.bytes

    def frame(self, number):
        at = self.begins + number % self.count * self.bytes + len(b"FRAME\n")
        light, part = self.width * self.height, self.half[0] * self.half[1]
        blue = self.data[at + light :][:part].reshape(self.half[::-1])
        red = self.data[at + light + part :][:part].reshape(self.half[::-1])
        return fit(rgb(self.data[at:][:light].reshape(self.height, self.width), blue, red))


def cif(name):
    return Film(f"{FOLDER}/y4m/{name}.y4m")


def film(name, start, step, count):
    source = cif(name)
    return [source.frame(start + number * step) for number in range(count)]


def scene(kind, name, step=1):
    paths = sorted(glob.glob(f"{FOLDER}/png/{kind}/{name}_*.png"))[::step]
    return [fit(np.asarray(photo(path))) for path in paths]


def sintel(name, step):
    source = Film(f"{FOLDER}/png/sintel/{name}.yuv", (1280, 545))
    return [source.frame(number) for number in range(0, source.count, step)]


def cuts(seed, rate, delay, count):
    """Other places again and again, at irregular times."""
    chance = random.Random(seed)
    places = [("y4m", name) for name in CUT_CIFS.split()]
    for kind in ("tos", "bbb"):
        paths = sorted(glob.glob(f"{FOLDER}/png/{kind}/*_00.png"))
        places += [(kind, os.path.basename(path)[:5]) for path in paths]
    out = []
    group = [place for place in places if place[0] == chance.choice(["y4m", "tos", "tos", "bbb"])]
    while len(out) < count:
        some = max(2, round(1000 / delay / rate * chance.uniform(0.7, 1.3)))
        kind, name = chance.choice(group or places)
        if kind == "y4m":
            start = chance.randrange(max(1, cif(name).count - 90))
            pictures = film(name, start, max(1, round(delay / 33)), some)
        else:
            pictures = scene(kind, name)[:some]
        for picture in pictures:
            if out and picture.shape != out[0].shape:
                size = out[0].shape[1::-1]
                larger = Image.fromarray(picture).resize(size, Image.Resampling.BICUBIC)
                picture = np.asarray(larger)
            out.append(picture)
    return out[:count]


# -- Photos that move --


def photo(path):
    return Image.open(path).convert("RGB")


def pan(path, right, down, count):
    """There and back."""
    image = photo(path)
    width, height = BOX
    if image.width < width + 150 or image.height < height + 100:
        size = image.width * 3 // 2, image.height * 3 // 2
        image = image.resize(size, Image.Resampling.BICUBIC)
    pixels = np.asarray(image)
    across, along = image.width - width, image.height - height
    out = []
    for number in range(count):
        x = abs((number * right + across) % (2 * across) - across)
        y = abs((number * down + along) % (2 * along) - along)
        out.append(pixels[y : y + height, x : x + width])
    return out


def zoom(path, more, count):
    image = photo(path)
    out = []
    for number in range(count):
        width = min(image.width, image.height * BOX[0] / BOX[1])
        width /= min((1 + more) ** number, 3.5)
        height = width * BOX[1] / BOX[0]
        x, y = image.width * 0.45, image.height * 0.45
        part = x - width * 0.45, y - height * 0.45, x + width * 0.55, y + height * 0.55
        out.append(np.asarray(image.resize(BOX, Image.Resampling.BICUBIC, box=part)))
    return out


def hand(path, strength, count, seed):
    chance = np.random.default_rng(seed)
    pixels = np.asarray(photo(path))
    height, width = 300, 440
    middle = np.array([pixels.shape[1] - width, pixels.shape[0] - height]) / 2
    speed, off, out = np.zeros(2), np.zeros(2), []
    for _ in range(count):
        speed = 0.8 * speed + chance.normal(0, strength * 0.6, 2)
        off = np.clip((off + speed) * 0.95, -middle + 1, middle - 1)
        x, y = (middle + off).astype(int)
        out.append(pixels[y : y + height, x : x + width])
    return out


# -- Drawn ones --


def font(size, mono=False):
    names = ["*Mono*Regular*"] if mono else []
    for name in names + ["*Sans-Regular*", "*"]:
        for path in glob.glob(f"/usr/share/fonts/**/{name}.ttf", recursive=True):
            return ImageFont.truetype(path, size)
    raise SystemExit("no font under /usr/share/fonts")


def cartoon(seed, count):
    """Somebody who walks through hills and trees, waves or talks."""
    chance = random.Random(seed)
    width, height = BOX

    def colour(low=40, high=255):
        return tuple(chance.randint(low, high) for _ in range(3))

    sky, far, near = colour(120), colour(60, 200), colour(40, 180)
    skin = chance.randint(200, 255), chance.randint(150, 220), chance.randint(110, 190)
    shirt, line = colour(), (20, 20, 20)
    walks, large = seed % 4 in (1, 3), 2.1 if seed % 4 == 0 else 1
    speed = chance.choice([2, 3, 5, 8])
    hills = [
        (chance.randint(0, 1400), chance.randint(60, 160), chance.randint(40, 120))
        for _ in range(12)
    ]
    trees = [
        (chance.randint(0, 1800), chance.randint(60, 120), colour(30, 200)) for _ in range(9)
    ]
    out = []
    for number in range(count):
        image = Image.new("RGB", BOX, sky)
        draw = ImageDraw.Draw(image)
        off = number * speed if walks else 0
        for x, wide, high in hills:
            x -= off * 0.4
            ground = height * 0.6
            draw.ellipse((x - wide, ground - high * 0.7, x + wide, ground + high * 1.6), fill=far)
        draw.rectangle((0, height * 0.68, width, height), fill=near)
        for x, high, leaves in trees:
            x, top = x - off, height * 0.7 - high
            draw.rectangle((x - 7, top, x + 7, height * 0.72), fill=(90, 60, 30), outline=line)
            draw.ellipse((x - 32, top - 45, x + 32, top + 20), fill=leaves, outline=line, width=3)
        middle, chest = width * 0.5, height * (0.5 if large > 1 else 0.52)
        bob = np.sin(number * 0.9) * 4 * (1 if walks else 0.4)

        def circle(x, y, wide, high, fill):
            left, top = middle + (x - wide) * large, chest + (y - high) * large + bob
            right, bottom = middle + (x + wide) * large, chest + (y + high) * large + bob
            draw.ellipse((left, top, right, bottom), fill=fill, outline=line, width=3)

        def limb(x, y, toX, toY, moves, fill, thick):
            start = middle + x * large, chest + y * large + bob
            end = middle + toX * large, chest + toY * large + (bob if moves else 0)
            draw.line((*start, *end), fill=fill, width=int(thick * large))

        swing = np.sin(number * 0.8) * 22 if walks else np.sin(number * 0.5) * 6
        for side in (1, -1):
            limb(0, 70, side * swing, 125, False, (40, 40, 90), 14)
        circle(0, 50, 28, 36, shirt)
        waves = seed % 4 == 2
        for side in (1, -1):
            hand_x = side * 46 + (swing if waves else 0)
            limb(side * 22, 35, hand_x, 60 - (abs(swing) * 2 if waves else 0), True, skin, 10)
        circle(0, -12, 34, 38, skin)
        blinks = number % 23 in (0, 1)
        for side in (1, -1):
            circle(side * 13, -18, 9, 2 if blinks else 10, (255, 255, 255))
            if not blinks:
                circle(side * 13 + 3, -17, 3, 4, (0, 0, 0))
        mouth = 0 if seed % 4 == 1 else number % 5
        circle(0, 8, 12, [2, 7, 4, 9, 3][mouth], (150, 30, 40))
        out.append(np.asarray(image))
    return out


WORDS = (
    "the quick brown fox jumps over lazy dog return value for each in range settings open file"
    " save window picture message server room user name list print result while true false none"
    " select from where"
).split()
SCREENS = ["type", "notch", "menu", "drag", "tabs", "smooth"]


def screen(seed, count, delay):
    """A window with text in which somebody types, scrolls, opens a menu, moves a window or changes
    tabs."""
    chance = random.Random(seed)
    width, height = 460, 300
    dark = seed % 2 == 1
    paper = (30, 31, 38) if dark else (255, 255, 255)
    ink = (215, 218, 225) if dark else (30, 30, 34)
    bar = (44, 46, 56) if dark else (236, 237, 240)
    size = chance.choice([11, 12, 13, 14])
    letters, high = font(size, seed % 3 != 0), int(size * 1.5)
    inks = [ink, ink, ink, (60, 130, 210), (200, 110, 60), (80, 160, 90)]
    lines = []
    for _ in range(400):
        indent = chance.randint(0, 4) * 2
        text = " ".join(chance.choice(WORDS) for _ in range(chance.randint(1, 11)))
        lines.append((indent, text, chance.choice(inks)))
    page = Image.new("RGB", (width - 80, high * 400), paper)
    draw = ImageDraw.Draw(page)
    for number, (indent, text, colour) in enumerate(lines):
        draw.text((8 + indent * 8, number * high + 3), text, font=letters, fill=colour)
    does, scrolled, tab, moved, out = SCREENS[seed % 6], 0, 0, 60, []
    typed = " ".join(chance.choice(WORDS) for _ in range(40))
    for number in range(count):
        now = number * delay / 1000
        if does == "notch" and number % max(1, chance.choice([350, 600, 900]) // delay) == 0:
            scrolled += 3 * high
        if does == "smooth" and int(now * 1.2) % 2 == 0:
            scrolled += round(140 * delay / 1000)
        image = Image.new("RGB", (width, height), bar)
        draw = ImageDraw.Draw(image)
        for item in range(9):
            chosen = item == (tab if does == "tabs" else 2)
            fill = (90, 120, 200) if chosen else tuple(int(part * 0.92) for part in bar)
            draw.rounded_rectangle((8, 34 + item * 26, 70, 52 + item * 26), 4, fill=fill)
        top = scrolled + (tab * 2500 if does == "tabs" else 0)
        image.paste(page.crop((0, top, width - 80, top + height - 24)), (80, 24))
        if does == "type":
            text = typed[: int(now * 9)][-48:]
            draw.rectangle((80, height - 34, width, height), fill=paper, outline=(128, 128, 128))
            draw.text((88, height - 28), text, font=letters, fill=ink)
            if int(now * 2) % 2 == 0:
                x = 90 + letters.getlength(text)
                draw.line((x, height - 30, x, height - 8), fill=ink)
        if does == "menu" and int(now * 1.5) % 2 == 1:
            draw.rectangle((150, 60, 320, 230), fill=bar, outline=(120, 120, 120))
            for item in range(7):
                text = WORDS[item * 3] + " " + WORDS[item + 4]
                draw.text((162, 68 + item * 22), text, font=letters, fill=ink)
        if does == "drag":
            moved += chance.choice([0, 6, 12])
            x, y = moved % 200 + 60, 40
            fill = (250, 250, 250) if dark else (52, 56, 70)
            draw.rectangle((x, y, x + 220, y + 150), fill=fill, outline=(100, 100, 100))
            draw.rectangle((x, y, x + 220, y + 20), fill=(80, 110, 190))
        if does == "tabs" and number and number % int(700 / delay) == 0:
            tab = (tab + 1) % 4
        x, y = width * 0.5 + np.sin(now * 2) * 90, height * 0.5 + np.cos(now * 1.3) * 70
        arrow = [(x, y), (x, y + 15), (x + 10, y + 10)]
        draw.polygon(arrow, fill=(0, 0, 0), outline=(255, 255, 255))
        out.append(np.asarray(image))
    return out


def text(width, height, size, speed, dark):
    """Lines that go up by so many pixels a picture."""
    count, words = 40, WORDS[:16]
    chance = random.Random(size * 100 + speed)
    page = Image.new("RGB", (width, height + count * speed + 50), (0,) * 3 if dark else (255,) * 3)
    draw, letters = ImageDraw.Draw(page), font(size)
    for y in range(0, page.height, int(size * 1.35)):
        line = " ".join(chance.choice(words) for _ in range(30))
        draw.text((4, y), line, font=letters, fill=(255,) * 3 if dark else (0,) * 3)
    pixels = np.asarray(page)
    return [pixels[number * speed :][:height] for number in range(count)]


# -- Which ones, and how many of them stop --


def gif(path):
    """The pictures of somebody's GIF, and how long each is shown. The first 150."""
    image, pictures, delays = Image.open(path), [], []
    for frame in ImageSequence.Iterator(image):
        delays.append(frame.info.get("duration", 100))
        picture = Image.new("RGBA", frame.size, BEHIND)
        picture.alpha_composite(frame.convert("RGBA"))
        scale = min(1, BOX[0] / picture.width, BOX[1] / picture.height)
        if scale < 1:
            size = [max(1, round(side * scale)) for side in picture.size]
            picture = picture.resize(size, Image.Resampling.BOX)
        pictures.append(np.asarray(picture.convert("RGB")))
        if len(pictures) == 150:
            break
    delay = int(np.median(delays))
    return pictures, 100 if delay < 20 else delay


def dithered(pictures, colours):
    some = np.concatenate(pictures[:: max(1, len(pictures) // 6)], 0)
    palette, dither = Image.fromarray(some).quantize(colours), Image.Dither.FLOYDSTEINBERG
    return [
        np.asarray(Image.fromarray(picture).quantize(palette=palette, dither=dither).convert("RGB"))
        for picture in pictures
    ]


def count(clips, *options):
    """What main.odin prints for these clips, each its pictures (RGB) and how long each is shown."""
    with tempfile.TemporaryDirectory(dir="/dev/shm") as folder:
        paths = []
        for pictures, delay in clips:
            height, width = pictures[0].shape[:2]
            clip = np.full((len(pictures), height, width, 4), 255, np.uint8)
            clip[..., :3] = np.stack(pictures)
            # Twice or more, for at least 60 pictures: what follows the last one can flash with it.
            loops = min(4, max(2, -(-60 // len(pictures)))) if len(pictures) > 1 else 1
            head = struct.pack("<4I2fI", width, height, len(pictures), delay, width, height, loops)
            paths.append(f"{folder}/{len(paths)}")
            with open(paths[-1], "wb") as file:
                file.write(head)
                clip.tofile(file)
        command = [COUNT, *options, *paths]
        answer = subprocess.run(command, capture_output=True, text=True, timeout=SECONDS_MAX)
    if answer.returncode != 0:
        raise SystemExit(f"{COUNT} ended with {answer.returncode}: {answer.stderr}")
    return answer.stdout.split(" ", 1)[1].strip()


def made(job):
    make, arguments, delay, colours = job
    pictures = make(*arguments)
    if make is gif:
        pictures, delay = pictures
    return dithered(pictures, colours) if colours else pictures, delay


def stops(job):
    """At which picture it stops by each count, or why it could not be made."""
    try:
        clip = made(job)
    except Exception as error:  # of a GIF that Pillow does not read, for example
        return repr(error)
    return [int(number) for number in count([clip]).split()]


def stop_together(jobs):
    return [int(number) for number in count(map(made, jobs), "--together").split()]


def limit():
    resource.setrlimit(resource.RLIMIT_AS, (MEMORY_MAX, MEMORY_MAX))


def clips():
    chance = random.Random(7)
    jobs = []

    def add(kind, delay, make, *arguments, both=True):
        for colours in (0, 128) if both else (0,):
            jobs.append((kind, (make, arguments, delay, colours)))

    for kind, names in CIFS.items():
        for name in names.split():
            count = cif(name).count
            for step, delay in ((3, 100), (2, 70), (1, 33)):
                for number in range(2):
                    start = chance.randrange(max(1, count - 90))
                    arguments = name, start, step, 3000 // delay
                    add(kind, delay, film, *arguments, both=number == 0)
    for kind in ("tos", "bbb"):
        paths = glob.glob(f"{FOLDER}/png/{kind}/*")
        for name in sorted({os.path.basename(path)[:5] for path in paths}):
            add("films", 80, scene, kind, name)
    for path in sorted(glob.glob(f"{FOLDER}/png/sintel/*.yuv")):
        name = os.path.basename(path)[:-4]
        add("films", 40, sintel, name, 1, both=False)
        add("films", 80, sintel, name, 2)
    for start in range(100, 1200, 75):
        add("films", 80, film, "trailer", start, 2, 36)
    for number, path in enumerate(sorted(glob.glob(f"{FOLDER}/png/kodak/*.png"))):
        delay, count = [100, 70, 50][number % 3], [30, 43, 60][number % 3]
        for right, down in ((2, 0), (4, 1), (8, 0), (12, 3)):
            add("pans over photos", delay, pan, path, right, down, count, both=right in (4, 12))
        for more in (0.01, 0.03):
            add("zooms over photos", delay, zoom, path, more, count, both=more == 0.03)
        for strength in (1.5, 4):
            arguments = path, strength, count, number
            add("photos in a trembling hand", delay, hand, *arguments, both=strength == 4)
    for rate in (1, 2, 3):
        for seed in range(24):
            delay, count = [100, 70][seed % 2], [30, 43][seed % 2]
            arguments = seed * 10 + rate, rate, delay, count
            add(f"{rate} cuts a second", delay, cuts, *arguments, both=seed % 2 == 0)
    for seed in range(24):
        delay, count = [100, 80, 60][seed % 3], [30, 38, 50][seed % 3]
        add("cartoons with flat colours", delay, cartoon, seed, count, both=False)
    for seed in range(36):
        delay, count = [100, 70][seed // 6 % 2], [30, 43][seed // 6 % 2]
        add("screen recordings", delay, screen, seed, count, delay, both=False)
    return jobs


def texts():
    return [
        (f"{speed:2d} pixels a picture", (text, (*size, letters, speed, dark), 50, 0))
        for speed in (1, 2, 3, 4, 5, 6, 7, 9, 11, 14)
        for size in (BOX, (320, 240), (240, 180), (200, 150))
        for letters in (11, 12, 13, 14, 16, 18, 20, 24, 28)
        for dark in (False, True)
    ]


def gifs():
    paths = sorted(glob.glob(f"{FOLDER}/**/*.gif", recursive=True))
    return [(os.path.basename(os.path.dirname(path)), (gif, (path,), 0, 0)) for path in paths]


def bad(side, name, every, bright, share, red=False):
    """Squares of so many pixels, each with a beat of its own, 30 pictures a second."""
    chance = np.random.default_rng(1)
    shape = -(-BOX[1] // side), -(-BOX[0] // side)
    begin, on = chance.random(shape) * every, chance.random(shape) < share
    pictures, levels = [], chance.random(shape) < 0.5
    for number in range(45):
        at = (number + np.floor(begin)) % every
        if name == "blink":
            levels = at < bright
        elif name == "wave":
            levels = 0.5 + 0.5 * np.sin(2 * np.pi * (number + begin) / every)
        else:  # whenever they like
            levels = levels ^ (chance.random(shape) < 1 / every)
        light = np.where(on, levels * 255.0, 0).astype(np.uint8)
        light = light.repeat(side, 0).repeat(side, 1)[: BOX[1], : BOX[0]]
        pictures.append(np.stack([light, light * (not red), light * (not red)], -1))
    return pictures


def bad_costs(job):
    arguments, together = job
    options = ["--times"] + ["--together"] * (together > 1)
    return count([(bad(*arguments), BEAT)] * together, *options)


def bads():
    patterns = [
        (side, name, every, bright, share)
        for side in (4, 8)
        for name, every, bright in (
            ("blink", 9, 4),
            ("blink", 12, 4),
            ("blink", 12, 2),
            ("blink", 16, 5),
            ("blink", 20, 3),
            ("blink", 30, 4),
            ("wave", 9, 0),
            ("wave", 12, 0),
            ("wave", 20, 0),
            ("wave", 30, 0),
            ("chance", 5, 0),
            ("chance", 16, 0),
            ("chance", 33, 0),
        )
        for share in (0.4, 0.7, 1)
    ]
    patterns += [(*pattern, True) for pattern in patterns if pattern[0] == 4 and pattern[-1] == 1]
    jobs = [(pattern, together) for together in (1, 4) for pattern in patterns]
    with concurrent.futures.ProcessPoolExecutor(JOBS, initializer=limit) as pool:
        costs = list(pool.map(bad_costs, jobs))
    slowest = lambda cost: float(cost.split("slowest ")[1].split()[0])
    for together in (1, 4):
        some = [(cost, pattern) for cost, (pattern, many) in zip(costs, jobs) if many == together]
        print(f"{together} at once, {len(some)} patterns, the slowest of them:")
        for cost, pattern in sorted(some, key=lambda one: -slowest(one[0]))[:8]:
            print(f"{cost}: {pattern}")
        print(sum("stops -1" in cost for cost, _ in some), "of them play on")


def main():
    kinds = {"clips": clips, "together": clips, "texts": texts, "gifs": gifs, "bad": None}
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode not in kinds or mode not in ("texts", "bad") and len(sys.argv) < 3:
        raise SystemExit(__doc__)
    if mode == "bad":
        return bads()
    wanted = sys.argv[3] if len(sys.argv) > 3 else ""
    jobs = [job for job in kinds[mode]() if wanted in job[0]]
    with concurrent.futures.ProcessPoolExecutor(JOBS, initializer=limit) as pool:
        if mode == "together":
            chance = random.Random(3)
            sets = [(many, chance.sample(jobs, many)) for many in (2, 3, 4) for _ in range(60)]
            chosen = [job for _, some in sets for job in some]
            alone = dict(zip(map(repr, chosen), pool.map(stops, [job for _, job in chosen])))
            sets = [
                (f"{many} at once", some)
                for many, some in sets
                if all(alone[repr(job)][-1] < 0 for job in some)
            ]
            some = [[job for _, job in one] for _, one in sets]
            jobs, answers = sets, list(pool.map(stop_together, some))
        else:
            answers = list(pool.map(stops, [job for _, job in jobs], chunksize=4))
    rows = {}
    for (kind, _), answer in zip(jobs, answers):
        rows.setdefault(kind, []).append(answer)
    rows["all"] = answers
    heads = "often", "in a second", "at once", "stopped"
    print(f"{'':28s}{'clips':>7s}" + "".join(f"{head:>18s}" for head in heads))
    for kind, some in rows.items():
        good = [answer for answer in some if isinstance(answer, list)]
        numbers = [sum(answer[at] >= 0 for answer in good) for at in range(len(heads))]
        shares = "".join(f"{number:9d} {number / len(good or [0]):7.1%}" for number in numbers)
        print(f"{kind:28s}{len(good):7d}{shares}")
    unread = [answer for answer in answers if isinstance(answer, str)]
    if unread:
        print(len(unread), "not read, the first of them:", unread[0][:200])
    if path := os.environ.get("GIF_FLASHES_ANSWERS"):
        with open(path, "w", encoding="utf-8") as file:
            rows = [[kind, repr(job), answer] for (kind, job), answer in zip(jobs, answers)]
            json.dump(rows, file)


if __name__ == "__main__":
    main()
