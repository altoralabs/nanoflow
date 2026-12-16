"""Verify, export or compile the Whisper Notes Nano runtime offline. Python 3.9+, no pip dependencies."""
# Copyright 2026 Whisper Notes. Apache-2.0
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

HERE = Path(__file__).resolve().parent
NAME = "cohere-transcribe-2-nano-coreml"
ARCHIVE = "978146f4df1c52f6ea76775f37abbeb07a6067a3c899604d73b495ec64ad60cd"
WEIGHTS = "3117ac87ef64128f80d73f519bd2e2f0238086989f8740f491d21bfa76a5bbed"
SPECS = {
    "M5": "07a71c3ae98f9f1bc981431eff36286fcbfa776c2516861b42d4cbef5e620110",
    "A14": "6276a36eb7fb04c5a87b38030447f07e58a36e181fa428c6f62f9f8b0e026522",
}
PROGRAMS = ("Alignment", "Audio", "BlockCall", "Buffer", "Forward", "LiveState", "Model",
            "Projection", "SafeReplay", "Specialized", "Text", "Timing", "TimingVocabulary",
            "PlaneCall", "WindowSchedule", "Ahead")
MODELS = ("CohereEncoder", "NanoCrossKV", "NanoDecoderStep", "NanoBoundary")
DATA = ("NanoCTC.bf16", "cohere_v2.json", "ctc_vocab.json", "mel_filters.bin", "tokenizer.json")
PARTS = ("Manifest.json", "Data/com.apple.CoreML/model.mlmodel", "Data/com.apple.CoreML/weights/weight.bin")
NOTICES = ("NOTICE-model", "NOTICE-WN", "LICENSE-WN")
GRAPH = ("assets.json", "design.json", "planes.json", "roster.json", "options.json", "Manifest.json", "model.mlmodel")

def need(ok, reason):
    if not ok:
        raise ValueError(reason)

def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1048576), b""):
            h.update(block)
    return h.hexdigest()

def sources():
    return ["Sources/" + name + ".swift" for name in PROGRAMS] + ["Runtime.swift", "CLI.swift"]

def verify_runtime():
    inventory = HERE / "SHA256SUMS"
    need(inventory == inventory.resolve(), "Linked inventory")
    records = inventory.read_text(encoding="utf-8").splitlines()
    names = set()
    for line in records:
        value, rel = line.split("  ", 1)
        file = HERE / rel
        need(rel and file.is_relative_to(HERE) and file.resolve() == file and file.is_file()
             and file.relative_to(HERE).as_posix() == rel and rel not in names, "Unexpected runtime path")
        need(digest(file) == value, "Changed runtime file " + rel)
        names.add(rel)
    required = set(sources() + ["prepare.py", "compare.py", "runtime.json", "README.md", "NOTICE", "LICENSE"])
    required.update("graphs/" + p + "/" + k for p in SPECS for k in GRAPH)
    required.update("notices/" + name for name in NOTICES)
    need(required <= names, "Incomplete runtime inventory")
    for profile, expected in SPECS.items():
        graph = HERE / "graphs" / profile
        meta = json.loads((graph / "assets.json").read_bytes())
        need(digest(graph / "model.mlmodel") == meta["spec"] == expected
             and meta["weights"] == WEIGHTS, "Unexpected " + profile + " model")
    pins = json.loads((HERE / "runtime.json").read_bytes())["base"]
    need(pins["archive_sha256"] == ARCHIVE, "Unknown weights revision")
    exact = set(DATA) | {name+".mlpackage/"+rel for name in MODELS for rel in PARTS}
    need(set(pins["model"]) == exact, "Unexpected model asset list")
    return pins["model"]

def extract(archive, folder, hashes):
    need(archive.is_file() and archive.stat().st_size == 518807947 and digest(archive) == ARCHIVE,
         "Expected the unmodified original model ZIP. See README.md and --weights.")
    with zipfile.ZipFile(archive) as z:
        for rel, h in hashes.items():
            item = z.getinfo(NAME + "/model/" + rel)
            need(0 < item.file_size <= 520_000_000 and not stat.S_ISLNK(item.external_attr >> 16),
                 "Invalid model entry")
            out = folder / rel
            out.parent.mkdir(exist_ok=True, parents=True)
            with z.open(item) as f, out.open("xb") as stream:
                shutil.copyfileobj(f, stream, 1048576)
            need(digest(out) == h, "Unexpected " + rel)
    need(digest(folder / "NanoDecoderStep.mlpackage" / PARTS[2]) == WEIGHTS, "Unexpected decoder")

def attach(base, profile):
    spec = HERE / "graphs" / profile
    frontier = base / "Frontier.mlpackage"
    for rel in PARTS:
        file = frontier / rel
        file.parent.mkdir(parents=True, exist_ok=True)
        origin = base / "NanoDecoderStep.mlpackage" / rel if rel == PARTS[2] else spec / file.name
        shutil.copyfile(origin, file)
    need(digest(frontier / PARTS[1]) == SPECS[profile] and digest(frontier / PARTS[2]) == WEIGHTS,
         "Incorrect graph or weights")
    shutil.copyfile(spec / "design.json", base / "design.json")
    (base / "profile.txt").write_text(profile + "\n", encoding="ascii")

def compile_model(source, target):
    subprocess.run(["xcrun", "coremlcompiler", "compile", source, target], check=True)
    compiled = target / (source.stem + ".mlmodelc")
    need((compiled / "model.mil").is_file(), "Compiler produced no model")
    if source.stem in ("NanoDecoderStep", "Frontier"):
        need(digest(compiled / "weights/weight.bin") == WEIGHTS, "Compiler changed decoder weights")

def build_mac(source, runtime):
    model = runtime / "data/model"
    extras = runtime / "compare/twin/search/inputs"
    model.mkdir(parents=True)
    extras.mkdir(parents=True)
    for name in MODELS:
        compile_model(source / (name + ".mlpackage"), model)
    compile_model(source / "Frontier.mlpackage", extras)
    for name in DATA:
        shutil.copyfile(source / name, model / name)
    shutil.copyfile(source / "design.json", extras / "design.json")
    shutil.copyfile(source / "profile.txt", runtime / "profile.txt")
    subprocess.run(["xcrun", "swiftc", "-O", "-whole-module-optimization", "-swift-version", "5",
                    "-target", "arm64-apple-macosx15.0", "-parse-as-library",
                    *[HERE / name for name in sources()], "-o", runtime / "nano"], check=True)

def run(args):
    os.umask(0o077)
    hashes = verify_runtime()
    if args.action == "check-source":
        print("Both graph definitions and runtime files verified. Weights not requested.")
        return
    archive = args.weights.expanduser().resolve(strict=True)
    out = None
    parent = None
    if args.action != "verify":
        need(args.output is not None, "Specify a new output directory")
        dest = args.output.expanduser().absolute()
        parent = dest.parent.resolve(strict=True)
        out = parent / dest.name
        need(parent.is_dir() and not os.path.lexists(out), "Choose an unused output directory")
    if args.action == "build":
        need(sys.platform == "darwin" and platform.machine() == "arm64"
             and int(platform.mac_ver()[0].split(".")[0]) >= 15, "Build on Apple silicon, macOS 15+")
    with tempfile.TemporaryDirectory(prefix="wn-nano-", dir=parent) as temp:
        source = Path(temp) / "source"
        extract(archive, source, hashes)
        if args.action == "verify":
            print("Verified both graphs, the Swift runtime, the original ZIP and all 17 model files.")
            return
        attach(source, args.profile)
        product = source
        if args.action == "build":
            product = Path(temp) / "runtime"
            build_mac(source, product)
        for name in ("LICENSE", "NOTICE", "runtime.json"):
            shutil.copyfile(HERE / name, product / name)
        (product / "notices").mkdir()
        for name in NOTICES:
            shutil.copyfile(HERE / "notices" / name, product / "notices" / name)
        need(not os.path.lexists(out), "Destination appeared during preparation")
        product.rename(out)
    print("Ready", out)

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("check-source", "verify", "export", "build"))
    parser.add_argument("output", type=Path, nargs="?", help="new directory for build or export")
    parser.add_argument("--profile", choices=tuple(SPECS), default="M5")
    parser.add_argument("--weights", type=Path, default=HERE / (NAME+".zip"), help="path to the original ZIP")
    opts = parser.parse_args()
    if opts.action in ("check-source", "verify") and opts.output is not None:
        parser.error("Only build and export take an output directory")
    try:
        run(opts)
    except (ValueError, OSError, KeyError, TypeError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        parser.exit(1, "Preparation stopped. " + str(error) + "\n")
