"""Shared fixtures. Three tiers, each opted into explicitly:

- default: repository checks (pins, patches, variants), CPU only, a few seconds.
- ``--tarball=<path>``: checks one built release tarball (contents, manifest; glibc and SASS on Linux, Mach-O
  linkage, deployment target and signatures on macOS). A downloaded tarball can be checked from a clone without
  its submodules (``pytest tests/test_tarball.py``): the checks that read an upstream checkout skip, saying so.
- ``--tarball=<path> --gpu``: also runs its binaries on this machine's GPU (CUDA, or Metal on Apple silicon).
"""

from __future__ import annotations

import json
import subprocess
import tarfile
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]

# The upstream each platform builds: Linux colabfold-cuda's ports, Apple silicon colabfold-metal's.
SOURCE = {"linux-x86_64": "cuda", "linux-aarch64": "cuda", "darwin-arm64": "metal"}


def checked_out(kind: str) -> bool:
    """Whether colabfold-<kind> and its nested cpp/ are checked out (a plain clone has them empty)."""
    return (ROOT / f"colabfold-{kind}" / "cpp/featurise/featurise.cpp").is_file()


def pytest_addoption(parser: pytest.Parser) -> None:
    parser.addoption("--tarball", default=None, help="a dist/localfold-*.tar.gz to check")
    parser.addoption("--gpu", action="store_true", help="run the tarball's binaries on this machine's GPU")
    parser.addoption(
        "--weights-dir",
        default=str(Path.home() / ".cache" / "localfold"),
        help="where GPU tests keep the LocalFold weights (downloaded when absent)",
    )


def pytest_configure(config: pytest.Config) -> None:
    config.addinivalue_line("markers", "tarball: needs --tarball")
    config.addinivalue_line("markers", "gpu: needs --tarball and --gpu")


def pytest_collection_modifyitems(config: pytest.Config, items: list[pytest.Item]) -> None:
    has_tarball = config.getoption("--tarball") is not None
    has_gpu = has_tarball and config.getoption("--gpu")
    for item in items:
        if "gpu" in item.keywords and not has_gpu:
            item.add_marker(pytest.mark.skip(reason="GPU test: pass --tarball=<path> --gpu"))
        elif "tarball" in item.keywords and not has_tarball:
            item.add_marker(pytest.mark.skip(reason="tarball test: pass --tarball=<path>"))


@pytest.fixture(scope="session")
def variants() -> dict[str, dict]:
    return json.loads((ROOT / "variants.json").read_text())["variants"]


@pytest.fixture(scope="session")
def tarball_path(request: pytest.FixtureRequest) -> Path:
    return Path(request.config.getoption("--tarball")).resolve()


@pytest.fixture(scope="session")
def unpacked(tarball_path: Path, tmp_path_factory: pytest.TempPathFactory) -> Path:
    """The tarball unpacked as proto-tools installs it: ``<site-packages>/localfold/``."""
    site = tmp_path_factory.mktemp("site-packages")
    with tarfile.open(tarball_path) as tar:
        (top,) = {Path(m.name).parts[0] for m in tar.getmembers()}
        tar.extractall(site, filter="tar")
    (site / top).rename(site / "localfold")
    return site / "localfold"


@pytest.fixture(scope="session")
def manifest(unpacked: Path) -> dict:
    return json.loads((unpacked / "manifest.json").read_text())


@pytest.fixture(scope="session")
def kind(manifest: dict) -> str:
    """The tarball's upstream: cuda or metal."""
    return SOURCE[manifest["platform"]]


@pytest.fixture
def linux_tarball(kind: str) -> None:
    if kind != "cuda":
        pytest.skip("a Linux (ELF, CUDA) check: this is a darwin tarball")


@pytest.fixture
def darwin_tarball(kind: str) -> None:
    if kind != "metal":
        pytest.skip("a macOS (Mach-O, Metal) check: this is a Linux tarball")


def git(*args: str, cwd: Path = ROOT) -> str:
    return subprocess.check_output(["git", *args], cwd=cwd, text=True).strip()
