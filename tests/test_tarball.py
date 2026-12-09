"""Checks on one built release tarball: what is in it, what it was built from, and where it can run."""

from __future__ import annotations

import hashlib
import re
import subprocess
from pathlib import Path

import pytest

from conftest import ROOT, git

pytestmark = pytest.mark.tarball

GLIBC_BASELINE = (2, 28)


def elf_files(unpacked: Path) -> list[Path]:
    return [p for p in unpacked.rglob("*") if p.is_file() and not p.is_symlink() and p.read_bytes()[:4] == b"\x7fELF"]


def test_checksum_file_matches(tarball_path: Path) -> None:
    recorded = Path(f"{tarball_path}.sha256").read_text().split()
    assert recorded == [hashlib.sha256(tarball_path.read_bytes()).hexdigest(), tarball_path.name]


def test_name_matches_manifest(tarball_path: Path, manifest: dict) -> None:
    expected = f"localfold-{manifest['version']}-{manifest['variant']}-{manifest['platform']}.tar.gz"
    assert tarball_path.name == expected


def test_manifest_matches_the_checkout(manifest: dict, variants: dict[str, dict]) -> None:
    """A tarball built from this checkout records its pins, patches and variant spec."""
    assert manifest["version"] == (ROOT / "VERSION").read_text().strip()
    assert manifest["colabfold_cuda_commit"] == git("-C", "colabfold-cuda", "rev-parse", "HEAD")
    assert manifest["colabfold_cpp_commit"] == git("-C", "colabfold-cuda/cpp", "rev-parse", "HEAD")
    assert manifest["patches"] == {
        p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted((ROOT / "patches/cuda").glob("*.patch"))
    }
    spec = variants[manifest["variant"]]
    assert {k: manifest[k] for k in spec} == spec
    assert f"release {spec['cuda']}," in manifest["toolchain"]["nvcc"]


def test_carries_the_upstream_licence(unpacked: Path) -> None:
    """Beerware asks only that the notice is kept; it travels with every binary."""
    assert (unpacked / "LICENSE").read_bytes() == (ROOT / "colabfold-cuda/LICENSE").read_bytes()


def test_has_every_port_and_the_featurisers(unpacked: Path, manifest: dict) -> None:
    assert sorted(p.name for p in (unpacked / "bin").iterdir()) == sorted(f"cf-{p}" for p in manifest["ports"])
    featurise = unpacked / "cpp/featurise"
    assert (featurise / "featurise").is_file()
    assert (featurise / "fetch-weights").is_symlink() and (featurise / "fetch-weights").resolve().exists()


def test_needs_no_newer_glibc_than_the_baseline(unpacked: Path) -> None:
    """Built against the 2.28 sysroot: runs on any glibc 2.28+ Linux (RHEL 8, Ubuntu 20.04, Modal's images)."""
    for elf in elf_files(unpacked):
        symbols = subprocess.check_output(["objdump", "-T", str(elf)], text=True)
        needed = {tuple(map(int, v.split("."))) for v in re.findall(r"GLIBC_(\d+(?:\.\d+)+)", symbols)}
        assert max(needed) <= GLIBC_BASELINE, f"{elf.name} needs glibc {'.'.join(map(str, max(needed)))}"


def test_ports_find_cublas_beside_the_package(unpacked: Path) -> None:
    for binary in (unpacked / "bin").iterdir():
        dynamic = subprocess.check_output(["readelf", "-d", str(binary)], text=True)
        assert "[$ORIGIN/../../nvidia/cublas/lib]" in dynamic, f"{binary.name} has no cuBLAS rpath"


def test_ports_carry_sass_for_every_listed_arch(unpacked: Path, manifest: dict) -> None:
    """Native code for each card the variant lists, so no card JIT-compiles PTX on its first fold."""
    for binary in (unpacked / "bin").iterdir():
        listing = subprocess.check_output(["cuobjdump", "--list-elf", str(binary)], text=True)
        found = {int(m) for m in re.findall(r"\.sm_(\d+)a?\.", listing)}
        assert found == set(manifest["archs"]), f"{binary.name}: SASS for {sorted(found)}, want {manifest['archs']}"
