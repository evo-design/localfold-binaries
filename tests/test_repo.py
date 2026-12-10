"""Repository checks: what a release is built from is pinned, clean, and consistent."""

from __future__ import annotations

import json
import re
import subprocess
from pathlib import Path

import pytest

from conftest import ROOT, SOURCE, git

KINDS = ["cuda", "metal"]


def test_submodules_are_checked_out_at_their_pins() -> None:
    """A '+' (moved), '-' (not initialised) or 'U' (conflict) means the build would not use the pin."""
    # (not git(): its strip() would eat the first line's status column)
    status = subprocess.check_output(["git", "submodule", "status", "--recursive"], cwd=ROOT, text=True).splitlines()
    assert {line.split()[1] for line in status} == {f"colabfold-{k}{s}" for k in KINDS for s in ("", "/cpp")}
    assert all(line.startswith(" ") for line in status), status


@pytest.mark.parametrize("kind", KINDS)
def test_upstream_checkout_is_unmodified(kind: str) -> None:
    """Changes to upstream are patches in patches/<kind>/, never edits in the submodule."""
    assert git("-C", f"colabfold-{kind}", "status", "--porcelain", "--ignore-submodules=none") == ""


@pytest.mark.parametrize("kind", KINDS)
@pytest.mark.parametrize("inside_repo", [False, True], ids=["outside-repo", "inside-repo"])
def test_every_patch_is_in_the_staged_tree(inside_repo: bool, kind: str, tmp_path: Path) -> None:
    """The same staging the build uses. Every patch's added lines must be in the staged files.

    Checked against the files, not the script's messages: staged under build/ (inside this repository),
    git apply once skipped every file and still exited 0.
    """
    base = ROOT / "build" / f"test-stage-{kind}" if inside_repo else tmp_path
    dest = base / "src"
    subprocess.run(["rm", "-rf", str(dest)], check=True)
    result = subprocess.run(
        ["bash", str(ROOT / "scripts/stage_source.sh"), kind, str(dest)], capture_output=True, text=True
    )
    assert result.returncode == 0, result.stderr
    patches = sorted((ROOT / "patches" / kind).glob("*.patch"))
    assert patches, f"patches/{kind}/ is empty"
    for patch in patches:
        for path, body in re.findall(r"^\+\+\+ b/(\S+)\n(.*?)(?=^diff --git|\Z)", patch.read_text(), flags=re.M | re.S):
            staged = (dest / path).read_text()
            added = [line[1:] for line in body.splitlines() if line.startswith("+")]
            assert added, f"{patch.name}: no lines added to {path}"
            missing = [line for line in added if line not in staged]
            assert not missing, f"{patch.name} is not in the staged {path}: {missing[:3]}"
    if inside_repo:
        subprocess.run(["rm", "-rf", str(base)], check=True)


def test_device_code_does_not_depend_on_the_build_machine(tmp_path: Path) -> None:
    """Two machines building one commit get byte-identical cubins, which needs two things.

    nvcc --split-compile 0 splits a module by the host's thread count (two DGX Sparks then disagreed in 15
    of 60 cubins), so the staged build compiles unsplit; and nvcc hashes a source file's real path into its
    internal-linkage symbols (relax_lib's, in cf-af2), so the build runs in one fixed directory.
    """
    dest = tmp_path / "src"
    subprocess.run(["bash", str(ROOT / "scripts/stage_source.sh"), "cuda", str(dest)], check=True, capture_output=True)
    nvcc_lines = [line for line in (dest / "build.sh").read_text().splitlines() if re.search(r"\bnvcc -O", line)]
    assert nvcc_lines, "upstream's compile lines moved: recheck patches/cuda/0002"
    assert all("--split-compile 1" in line for line in nvcc_lines), nvcc_lines
    assert not re.search(r"--split-compile (?!1\b)", (dest / "build.sh").read_text())
    build = (ROOT / "build.sh").read_text()
    assert re.search(r"^fixed=/[^$\s]+$", build, flags=re.M), "the build directory must be a fixed absolute path"
    assert re.search(r'^work="\$fixed/\$variant-\$platform"$', build, flags=re.M)


def test_metal_build_is_portable(variants: dict[str, dict], tmp_path: Path) -> None:
    """The staged colabfold-metal builds for the variant's oldest macOS (0003), and names its embedded kernel
    sources relative to the source root (0002), not by the checkout's path."""
    dest = tmp_path / "src"
    subprocess.run(["bash", str(ROOT / "scripts/stage_source.sh"), "metal", str(dest)], check=True, capture_output=True)
    build = (dest / "build.sh").read_text()
    targets = re.findall(r"^export MACOSX_DEPLOYMENT_TARGET=(\S+)$", build, flags=re.M)
    assert targets == [variants["metal"]["platforms"]["darwin-arm64"]["min_macos"]], targets
    assert "os.path.relpath(f, root)" in build and "/metal/" not in build


def test_patches_leave_the_shared_cpp_tree_alone() -> None:
    """cpp/ is colabfold-cpp, shared byte for byte by colabfold-cuda and colabfold-metal: no patch touches it."""
    for patch in (ROOT / "patches").glob("*/*.patch"):
        touched = re.findall(r"^\+\+\+ b/(\S+)", patch.read_text(), flags=re.M)
        assert touched, f"{patch.name} touches no file"
        assert not [t for t in touched if t.startswith("cpp/")], f"{patch.name} edits cpp/: {touched}"


VARIANTS = json.loads((ROOT / "variants.json").read_text())["variants"]
BUILDS = [(name, platform) for name, spec in VARIANTS.items() for platform in spec["platforms"]]
CUDA_BUILDS = [(n, p) for n, p in BUILDS if SOURCE[p] == "cuda"]
SYSROOT = {"linux-x86_64": "sysroot_linux-64", "linux-aarch64": "sysroot_linux-aarch64"}


@pytest.mark.parametrize(("name", "platform"), CUDA_BUILDS, ids=[f"{n}-{p}" for n, p in CUDA_BUILDS])
def test_variant_toolchain_pins_its_cuda(name: str, platform: str) -> None:
    """The env file's nvcc and cuBLAS are the variant's CUDA release, so the binaries need its driver, no newer."""
    path = f"envs/build-{name}-{platform}.yml"
    env = (ROOT / path).read_text()
    cuda = VARIANTS[name]["cuda"]
    for package in ("cuda-nvcc", "cuda-cudart-dev", "cuda-cupti-dev", "libcublas-dev", "cuda-cuobjdump"):
        pin = re.search(rf"^\s+- {package}=(\S+)", env, flags=re.M)
        assert pin, f"{path} does not pin {package}"
        # (cuBLAS numbers its releases 12.<cuda minor>.x too)
        assert pin.group(1).startswith(f"{cuda}."), f"{package}={pin.group(1)} is not CUDA {cuda}"
    assert re.search(rf"^\s+- {SYSROOT[platform]}=2\.28$", env, flags=re.M), "glibc baseline must stay 2.28"
    # The runtime wheel proto-tools installs beside the binaries is the cuBLAS they were linked against.
    assert re.search(rf"^\s+- libcublas-dev={re.escape(VARIANTS[name]['cublas'])}$", env, flags=re.M)


def test_metal_toolchain_pins_the_test_run() -> None:
    """Xcode's clang cannot be pinned in an env file (build.sh records it): the env pins exactly the test run."""
    env = (ROOT / "envs/build-metal-darwin-arm64.yml").read_text()
    assert dict(re.findall(r"^\s+- ([\w.-]+)=(\S+)", env, flags=re.M)) == {"python": "3.12.16", "pytest": "9.2.0"}


def test_toolchains_agree_across_platforms() -> None:
    """One variant is one toolchain: its env files differ only in the platform's sysroot package."""
    for name, spec in VARIANTS.items():
        if any(SOURCE[p] != "cuda" for p in spec["platforms"]):
            continue
        pins = {}
        for platform in spec["platforms"]:
            text = (ROOT / f"envs/build-{name}-{platform}.yml").read_text()
            found = dict(re.findall(r"^\s+- ([\w.-]+)=(\S+)", text, flags=re.M))
            found.pop(SYSROOT[platform])
            pins[platform] = found
        assert len({tuple(sorted(p.items())) for p in pins.values()}) == 1, f"{name}: {pins}"


def test_every_env_file_is_a_listed_build() -> None:
    listed = {f"build-{n}-{p}.yml" for n, p in BUILDS}
    assert {p.name for p in (ROOT / "envs").glob("*.yml")} == listed


def test_variants_are_well_formed() -> None:
    """A variant builds one upstream: CUDA ones name their toolkit, cuBLAS, driver floor and archs, Metal ones the
    oldest macOS they start on."""
    for name, spec in VARIANTS.items():
        assert set(spec["ports"]) <= {"af3", "af2", "ef2", "bioemu2", "rfd4p", "msap", "mfold"}, name
        assert spec["platforms"] and set(spec["platforms"]) <= set(SOURCE), name
        (kind,) = {SOURCE[p] for p in spec["platforms"]}
        if kind == "metal":
            assert set(spec) == {"ports", "platforms"}, name
            for platform, build in spec["platforms"].items():
                assert set(build) == {"min_macos"}, f"{name} {platform}"
                assert re.fullmatch(r"1[3-9]\.\d+|[2-9]\d\.\d+", build["min_macos"]), f"{name} {platform}"
            continue
        assert set(spec) == {"cuda", "cublas", "min_driver", "ports", "platforms"}, name
        for platform, build in spec["platforms"].items():
            where = f"{name} {platform}"
            archs = build["archs"]
            assert set(build) == {"archs"}, where
            # Compute capabilities as upstream's build.sh takes them: "100a" is the arch-specific target.
            assert all(re.fullmatch(r"\d+a?", a) for a in archs), where
            numbers = [int(a.removesuffix("a")) for a in archs]
            assert numbers == sorted(numbers) and min(numbers) >= 75 and len(set(archs)) == len(archs), where
            # The last is the PTX newer cards JIT from: plain, since arch-specific PTX runs on its own card only.
            assert not archs[-1].endswith("a"), where
            # Arch-specific code runs on its exact card only, so the family's plain target ships beside it
            # (sm_100a alone would leave a B300, compute capability 10.3, nothing to run).
            for a in archs:
                if a.endswith("a"):
                    assert a.removesuffix("a") in archs, f"{where}: {a} without {a[:-1]}"
            # Blackwell (sm_100, sm_120) needs CUDA 12.8, which needs driver 570.
            if max(numbers) >= 100:
                assert tuple(map(int, spec["cuda"].split("."))) >= (12, 8) and spec["min_driver"] >= 570, where


def test_version_has_a_changelog_entry() -> None:
    version = (ROOT / "VERSION").read_text().strip()
    assert re.fullmatch(r"\d+\.\d+\.\d+", version), version
    first = re.search(r"^## (\S+)", (ROOT / "CHANGELOG.md").read_text(), flags=re.M)
    assert first and first.group(1) == version, "CHANGELOG.md's top entry must be VERSION"


def test_changelog_records_the_current_pins() -> None:
    """The top entry names the upstream commits it was built from: colabfold-cuda, colabfold-metal and their cpp/."""
    text = (ROOT / "CHANGELOG.md").read_text()
    top = text.split("\n## ")[1]
    for path in ("colabfold-cuda", "colabfold-cuda/cpp", "colabfold-metal", "colabfold-metal/cpp"):
        sha = git("-C", path, "rev-parse", "HEAD")
        assert sha[:12] in top, f"CHANGELOG.md's top entry does not name {path} at {sha[:12]}"


def test_tracked_files_name_no_user_or_cluster_path() -> None:
    """The repository is public: no tracked file (the submodules aside) names a user's home or a cluster path."""
    from test_tarball import PERSONAL_PATH

    files = git("ls-files").splitlines()
    for name in files:
        path = ROOT / name
        if path.is_file() and not path.is_symlink():
            found = sorted({m.decode() for m in PERSONAL_PATH.findall(path.read_bytes())})
            assert not found, f"{name} names {found[:5]}"


def test_changelog_top_entry_is_written() -> None:
    """scripts/bump.sh leaves a TODO in the new entry; a release says what changed."""
    top = (ROOT / "CHANGELOG.md").read_text().split("\n## ")[1]
    assert "TODO" not in top, "fill in CHANGELOG.md's top entry (scripts/bump.sh left a TODO)"
