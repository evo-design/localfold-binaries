"""Run one tarball's binaries on this machine's GPU (CUDA, or Metal on Apple silicon), installed the way proto-tools
installs them.

The weights download on first use into --weights-dir (Boltz-2's bundle, AlphaFold 2's model 1 and ESMFold2's
default model: about 1.5 GB). Folds are single sequence, so nothing is sent to an alignment server.
"""

from __future__ import annotations

import json
import math
import os
import re
import platform
import shutil
import subprocess
import sys
import time
from pathlib import Path

import pytest

pytestmark = pytest.mark.gpu

SEQUENCE = "GWSTELEKHREELKEFLKKEGITNVEIRIDNGRLEVRVEGGTERLKRFLEELRQKLEKKGYTVDIKIE"  # 6MRR, 68 residues
AF3_FLAGS = ["--model=boltz2", f"--sequence={SEQUENCE}", "--seed=42"]


@pytest.fixture(scope="session")
def site(unpacked: Path, manifest: dict, kind: str) -> Path:
    """<site-packages> holding the tarball as localfold/ and, for CUDA, the pinned cuBLAS wheel beside it, as nvidia/
    (Metal needs nothing beside it: the ports link only the system's libraries)."""
    machine = {"linux-x86_64": "x86_64", "linux-aarch64": "aarch64", "darwin-arm64": "arm64"}[manifest["platform"]]
    assert platform.machine() == machine, f"a {manifest['platform']} tarball cannot run on {platform.machine()}"
    site = unpacked.parent
    if kind == "metal":
        return site
    subprocess.run(
        [sys.executable, "-m", "pip", "install", "--quiet", "--no-deps", "--no-cache-dir", "--target", str(site),
         f"nvidia-cublas-cu12=={manifest['cublas']}"],
        check=True,
    )
    return site


@pytest.fixture(scope="session")
def weights_dir(request: pytest.FixtureRequest) -> Path:
    return Path(request.config.getoption("--weights-dir"))


def run(binary: Path, *flags: str, cwd: Path, weights_dir: Path, timeout: float = 1800) -> subprocess.CompletedProcess:
    result = subprocess.run(
        [str(binary), *flags, f"--weights-dir={weights_dir}"],
        cwd=cwd, capture_output=True, text=True, timeout=timeout,
    )
    assert result.returncode == 0, f"{binary.name} {' '.join(flags)}\n{result.stdout[-2000:]}\n{result.stderr[-2000:]}"
    return result


def outputs(pdb: Path) -> dict[str, bytes]:
    stem = pdb.with_suffix("")
    return {
        "structure": pdb.read_bytes(),
        "confidences": Path(f"{stem}_confidences.json").read_bytes(),
        "summary": Path(f"{stem}_summary_confidences.json").read_bytes(),
    }


@pytest.fixture(scope="session")
def af3_cold(site: Path, weights_dir: Path, tmp_path_factory: pytest.TempPathFactory) -> dict[str, dict[str, bytes]]:
    """The same Boltz-2 fold, cold, with and without --save-pde."""
    cf_af3 = site / "localfold/bin/cf-af3"
    work = tmp_path_factory.mktemp("af3")
    run(cf_af3, *AF3_FLAGS, "--out=plain.pdb", cwd=work, weights_dir=weights_dir)
    run(cf_af3, *AF3_FLAGS, "--save-pde", "--out=pde.pdb", cwd=work, weights_dir=weights_dir)
    return {"plain": outputs(work / "plain.pdb"), "pde": outputs(work / "pde.pdb")}


def test_every_port_starts(site: Path, manifest: dict, kind: str) -> None:
    """Each binary loads: cuBLAS resolves through the rpath and the driver accepts the build, or, on macOS, dyld and
    the kernel's signature check let it run."""
    for port in manifest["ports"]:
        binary = site / f"localfold/bin/cf-{port}"
        # (Metal's cf-rfd4p has no --help: with no arguments it prints its usage and exits 2)
        flags, code = ([], 2) if (kind, port) == ("metal", "rfd4p") else (["--help"], 0)
        result = subprocess.run([str(binary), *flags], capture_output=True, text=True, timeout=120)
        assert "error while loading shared libraries" not in result.stderr, result.stderr
        assert "dyld" not in result.stderr, result.stderr
        assert result.returncode == code, f"cf-{port} {' '.join(flags)}: {result.returncode} {result.stderr[-1000:]}"
        assert "usage" in (result.stdout + result.stderr).lower(), f"cf-{port}: no usage text"


def test_save_pde_writes_the_pde_matrix(af3_cold: dict[str, dict[str, bytes]]) -> None:
    confidences = json.loads(af3_cold["pde"]["confidences"])
    n = len(confidences["token_res_ids"])
    pde = confidences["pde"]
    assert len(pde) == n and all(len(row) == n for row in pde)
    values = [v for row in pde for v in row]
    assert all(math.isfinite(v) and 0 <= v <= 32 for v in values), "PDE is an expected distance error over [0, 32] A"
    assert max(values) > 0, "an all-zero PDE was never computed"
    # A predicted distance error is symmetric (the head symmetrises it), unlike the PAE.
    assert all(abs(pde[i][j] - pde[j][i]) <= 0.011 for i in range(n) for j in range(n))


def test_save_pde_changes_nothing_else(af3_cold: dict[str, dict[str, bytes]]) -> None:
    """Without the flag the outputs are upstream's; with it they gain the pde key and nothing else."""
    plain, pde = af3_cold["plain"], af3_cold["pde"]
    assert "pde" not in json.loads(plain["confidences"])
    assert pde["structure"] == plain["structure"]
    assert pde["summary"] == plain["summary"]
    with_pde = json.loads(pde["confidences"])
    del with_pde["pde"]
    assert with_pde == json.loads(plain["confidences"])


def test_served_fold_matches_the_cold_fold(
    site: Path, weights_dir: Path, af3_cold: dict[str, dict[str, bytes]], tmp_path: Path
) -> None:
    """A resident server takes --save-pde per job and writes byte-identical outputs, after another job too."""
    cf_af3 = site / "localfold/bin/cf-af3"
    jobs = tmp_path / "jobs"
    jobs.mkdir()
    log = tmp_path / "server.log"
    with log.open("w") as sink:
        server = subprocess.Popen(
            [str(cf_af3), "--model=boltz2", f"--serve={jobs}", f"--weights-dir={weights_dir}"],
            cwd=tmp_path, stdout=sink, stderr=subprocess.STDOUT,
        )
    try:
        deadline = time.monotonic() + 600
        while "serving" not in log.read_text():
            assert server.poll() is None, f"the server exited: {log.read_text()[-1000:]}"
            assert time.monotonic() < deadline, f"the server never came up: {log.read_text()[-1000:]}"
            time.sleep(0.1)
        client = [f"--server={jobs}", f"--sequence={SEQUENCE}", "--seed=42"]
        run(cf_af3, *client, "--out=first.pdb", cwd=tmp_path, weights_dir=weights_dir)
        run(cf_af3, *client, "--save-pde", "--out=warm.pdb", cwd=tmp_path, weights_dir=weights_dir)
    finally:
        server.terminate()
        server.wait(timeout=60)
    assert outputs(tmp_path / "first.pdb") == af3_cold["plain"]
    assert outputs(tmp_path / "warm.pdb") == af3_cold["pde"]


@pytest.mark.parametrize("port", ["af2", "ef2"])
def test_port_folds(port: str, site: Path, weights_dir: Path, tmp_path: Path) -> None:
    """The other structure ports fold 6MRR with their default models and write pLDDT in the B-factors."""
    run(site / f"localfold/bin/cf-{port}", f"--sequence={SEQUENCE}", "--out=fold.pdb",
        cwd=tmp_path, weights_dir=weights_dir)
    atoms = [line for line in (tmp_path / "fold.pdb").read_text().splitlines() if line.startswith("ATOM")]
    assert len({line[22:26] for line in atoms}) == len(SEQUENCE)
    plddt = [float(line[60:66]) for line in atoms]
    assert all(0 <= v <= 100 for v in plddt) and max(plddt) > 0


def test_rfd4p_designs_the_job_twice_alike(site: Path, weights_dir: Path, tmp_path: Path) -> None:
    """RFD4-Proteina designs upstream's gate-fold job (helix, loop, helix: 24 + 5 + 24 residues), and the
    same seed designs the same backbone. The first run fetches the int8 bundle (about 470 MB)."""
    job = tmp_path / "job.json"
    job.write_text(json.dumps({"contig": "h1:24-24P,l1:5-5P,h2:24-24P", "nsteps": 60, "recycleSchedule": "low"}))
    cf_rfd4p = site / "localfold/bin/cf-rfd4p"
    for k in (1, 2):
        run(cf_rfd4p, f"--job={job}", "--seed=7", f"--out=design{k}.pdb", f"--work-dir={tmp_path / f'work{k}'}",
            cwd=tmp_path, weights_dir=weights_dir)
    atoms = [line for line in (tmp_path / "design1.pdb").read_text().splitlines() if line.startswith("ATOM")]
    ca = [line for line in atoms if line[12:16].strip() == "CA"]
    assert len(ca) == 53, f"{len(ca)} residues"
    assert all(math.isfinite(float(line[30 + 8 * i:38 + 8 * i])) for line in atoms for i in range(3))
    assert (tmp_path / "design1.pdb").read_bytes() == (tmp_path / "design2.pdb").read_bytes()


def fresh_weights(weights_dir: Path, into: Path) -> Path:
    """A weights directory that holds the cached Boltz-2 blob but not its decompression, so a fold decompresses it."""
    cached = weights_dir / "af3am-boltz2"
    blobs = sorted(cached.glob("*.bin.zst"))
    assert blobs, f"no Boltz-2 blob in {cached} (af3_cold downloads it)"
    fresh = into / "weights"
    for entry in weights_dir.iterdir():
        if entry.name != cached.name:
            (fresh / entry.name).parent.mkdir(parents=True, exist_ok=True)
            (fresh / entry.name).symlink_to(entry)
    (fresh / cached.name).mkdir(parents=True)
    for entry in cached.iterdir():
        if entry.name.endswith(".raw") or ".raw.part." in entry.name or entry.name == ".fetch.lock":
            continue
        target = fresh / cached.name / entry.name
        if entry.name.endswith(".bin.zst"):
            # Linked hard, or copied: the port takes the blob's realpath() and decompresses beside it, so a
            # symlink would lead it back to the cache's own <blob>.raw and nothing would be decompressed.
            try:
                os.link(entry, target)
            except OSError:
                shutil.copyfile(entry, target)
        else:
            target.symlink_to(entry)
    return fresh


def test_af3_decompresses_its_weights_with_the_bundled_libzstd(
    site: Path, weights_dir: Path, af3_cold: dict[str, dict[str, bytes]], tmp_path: Path, linux_tarball: None
) -> None:
    """af3-any-model's *.bin.zst weights are decompressed on first use through dlopen("libzstd.so.1"), which
    must find lib/libzstd.so.1 through the binary's DT_RPATH, ahead of any host copy or LD_LIBRARY_PATH.

    A fresh weights directory holds a hard link to (or a copy of) the cached blob, so this run decompresses it again.
    """
    cached = weights_dir / "af3am-boltz2"
    fresh = fresh_weights(weights_dir, tmp_path)
    # (LD_LIBRARY_PATH kept: a container finds the driver through it, and DT_RPATH is searched before it anyway)
    env = os.environ | {"LD_DEBUG": "libs"}
    result = subprocess.run(
        [str(site / "localfold/bin/cf-af3"), *AF3_FLAGS, "--out=fresh.pdb", f"--weights-dir={fresh}"],
        cwd=tmp_path, capture_output=True, text=True, timeout=1800, env=env,
    )
    assert result.returncode == 0, result.stderr[-2000:]
    assert any(p.is_dir() for p in (fresh / cached.name).glob("*.bin.zst.raw")), "the blob was not decompressed"
    loaded = set(re.findall(r"calling init: (\S*libzstd\.so[.\d]*)", result.stderr))
    assert loaded, "libzstd was never loaded"
    assert {os.path.realpath(p) for p in loaded} == {os.path.realpath(site / "localfold/lib/libzstd.so.1")}, loaded
    assert (tmp_path / "fresh.pdb").read_bytes() == af3_cold["plain"]["structure"]


def test_af3_decompresses_its_weights_with_no_libzstd(
    site: Path, weights_dir: Path, af3_cold: dict[str, dict[str, bytes]], tmp_path: Path, darwin_tarball: None
) -> None:
    """macOS has no libzstd: Metal's ports link zstd's decoder in, so a fresh blob decompresses with none loaded."""
    cached = weights_dir / "af3am-boltz2"
    fresh = fresh_weights(weights_dir, tmp_path)
    env = os.environ | {"DYLD_PRINT_LIBRARIES": "1"}
    result = subprocess.run(
        [str(site / "localfold/bin/cf-af3"), *AF3_FLAGS, "--out=fresh.pdb", f"--weights-dir={fresh}"],
        cwd=tmp_path, capture_output=True, text=True, timeout=1800, env=env,
    )
    assert result.returncode == 0, result.stderr[-2000:]
    assert any(p.is_dir() for p in (fresh / cached.name).glob("*.bin.zst.raw")), "the blob was not decompressed"
    loaded = re.findall(r"dyld\S*: <\S+> (\S+)", result.stderr)
    assert loaded, "DYLD_PRINT_LIBRARIES printed nothing"
    assert not [lib for lib in loaded if "zstd" in lib], [lib for lib in loaded if "zstd" in lib]
    assert (tmp_path / "fresh.pdb").read_bytes() == af3_cold["plain"]["structure"]
