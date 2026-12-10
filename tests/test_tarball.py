"""Checks on one built release tarball: what is in it, what it was built from, and where it can run."""

from __future__ import annotations

import hashlib
import os
import re
import subprocess
import sys
from pathlib import Path

import pytest

from conftest import ROOT, checked_out, git

pytestmark = pytest.mark.tarball

GLIBC_BASELINE = (2, 28)


def elf_files(unpacked: Path) -> list[Path]:
    return [p for p in unpacked.rglob("*") if p.is_file() and not p.is_symlink() and p.read_bytes()[:4] == b"\x7fELF"]


def test_checksum_file_matches(tarball_path: Path, manifest: dict) -> None:
    """Against build.sh's <tarball>.sha256, or, for one downloaded from a release, its SHA256SUMS-<platform>.txt."""
    digest = hashlib.sha256(tarball_path.read_bytes()).hexdigest()
    own = Path(f"{tarball_path}.sha256")
    sums = tarball_path.parent / f"SHA256SUMS-{manifest['platform']}.txt"
    if own.exists():
        assert own.read_text().split() == [digest, tarball_path.name]
    elif sums.exists():
        listed = dict(reversed(line.split()) for line in sums.read_text().splitlines() if line.strip())
        assert listed.get(tarball_path.name) == digest, f"{sums.name} does not list {tarball_path.name} at {digest}"
    else:
        pytest.skip(f"no {own.name} or {sums.name} beside the tarball")


def test_name_matches_manifest(tarball_path: Path, manifest: dict) -> None:
    expected = f"localfold-{manifest['version']}-{manifest['variant']}-{manifest['platform']}.tar.gz"
    assert tarball_path.name == expected


def test_manifest_matches_the_checkout(manifest: dict, variants: dict[str, dict], kind: str) -> None:
    """A tarball built from this checkout records its pins, patches and variant spec.

    The upstream pin is read from this repository's tree, so a clone without its submodules checks it too.
    """
    assert manifest["version"] == (ROOT / "VERSION").read_text().strip()
    assert manifest[f"colabfold_{kind}_commit"] == git("rev-parse", f"HEAD:colabfold-{kind}")
    assert manifest["patches"] == {
        p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted((ROOT / "patches" / kind).glob("*.patch"))
    }
    spec = variants[manifest["variant"]]
    assert {k: manifest[k] for k in spec if k != "platforms"} == {k: v for k, v in spec.items() if k != "platforms"}
    build = spec["platforms"][manifest["platform"]]
    assert {k: manifest[k] for k in build} == build
    if kind == "cuda":
        assert f"release {spec['cuda']}," in manifest["toolchain"]["nvcc"]
    else:
        assert manifest["toolchain"]["deployment_target"] == build["min_macos"]
        assert manifest["toolchain"]["clang"].startswith("Apple clang version ") and manifest["toolchain"]["sdk"]


def test_manifest_names_the_nested_cpp_pin(manifest: dict, kind: str) -> None:
    if not checked_out(kind):
        pytest.skip(f"colabfold-{kind} is not checked out (git submodule update --init --recursive)")
    assert manifest["colabfold_cpp_commit"] == git("-C", f"colabfold-{kind}/cpp", "rev-parse", "HEAD")


def test_carries_the_upstream_licence(unpacked: Path, kind: str) -> None:
    """Beerware asks only that the notice is kept; it travels with every binary."""
    if not checked_out(kind):
        pytest.skip(f"colabfold-{kind} is not checked out (git submodule update --init --recursive)")
    assert (unpacked / "LICENSE").read_bytes() == (ROOT / f"colabfold-{kind}/LICENSE").read_bytes()


def test_has_every_port_and_the_featurisers(unpacked: Path, manifest: dict) -> None:
    assert sorted(p.name for p in (unpacked / "bin").iterdir()) == sorted(f"cf-{p}" for p in manifest["ports"])
    featurise = unpacked / "cpp/featurise"
    assert (featurise / "featurise").is_file()
    assert (featurise / "fetch-weights").is_symlink() and (featurise / "fetch-weights").resolve().exists()


def test_needs_no_newer_glibc_than_the_baseline(unpacked: Path, manifest: dict, linux_tarball: None) -> None:
    """Built against the 2.28 sysroot: runs on any glibc 2.28+ Linux (RHEL 8, Ubuntu 20.04, Modal's images)."""
    machine = {"linux-x86_64": "x86-64", "linux-aarch64": "aarch64"}[manifest["platform"]]
    for elf in elf_files(unpacked):
        header = subprocess.check_output(["objdump", "-f", str(elf)], text=True)
        assert machine in header, f"{elf.name} is not a {manifest['platform']} binary: {header}"
        symbols = subprocess.check_output(["objdump", "-T", str(elf)], text=True)
        needed = {tuple(map(int, v.split("."))) for v in re.findall(r"GLIBC_(\d+(?:\.\d+)+)", symbols)}
        assert max(needed) <= GLIBC_BASELINE, f"{elf.name} needs glibc {'.'.join(map(str, max(needed)))}"


# What a host is trusted to provide: glibc's own libraries. Everything else is bundled in lib/ or is the
# pinned nvidia-cublas-cu12 wheel installed beside the package.
GLIBC_LIBRARIES = {"libc.so.6", "libm.so.6", "libdl.so.2", "librt.so.1", "libpthread.so.0"}
LOADER = {"linux-x86_64": "ld-linux-x86-64.so.2", "linux-aarch64": "ld-linux-aarch64.so.1"}
CUBLAS_LIBRARIES = {"libcublas.so.12", "libcublasLt.so.12"}
EXPECTED_RPATH = {
    "bin": "$ORIGIN/../lib:$ORIGIN/../../nvidia/cublas/lib",
    "cpp/featurise": "$ORIGIN/../../lib",
    "lib": "$ORIGIN",
}


def dynamic(elf: Path) -> tuple[set[str], str | None, str | None]:
    """An ELF's NEEDED libraries, DT_RPATH and DT_RUNPATH."""
    text = subprocess.check_output(["readelf", "-d", str(elf)], text=True)
    needed = set(re.findall(r"\(NEEDED\)\s+Shared library: \[(.+?)\]", text))
    rpath = re.search(r"\(RPATH\)\s+Library rpath: \[(.*?)\]", text)
    runpath = re.search(r"\(RUNPATH\)\s+Library runpath: \[(.*?)\]", text)
    return needed, rpath and rpath.group(1), runpath and runpath.group(1)


def test_every_library_is_glibc_bundled_or_cublas(unpacked: Path, manifest: dict, linux_tarball: None) -> None:
    bundled = {p.name for p in (unpacked / "lib").iterdir()}
    assert bundled == {"libstdc++.so.6", "libgcc_s.so.1", "libzstd.so.1"}
    host = GLIBC_LIBRARIES | {LOADER[manifest["platform"]]}
    for elf in elf_files(unpacked):
        needed, _, _ = dynamic(elf)
        stray = needed - host - bundled - CUBLAS_LIBRARIES
        assert not stray, f"{elf.relative_to(unpacked)} needs {sorted(stray)}, which a host need not have"


def test_search_paths_are_exact_and_relative(unpacked: Path, linux_tarball: None) -> None:
    """DT_RPATH, so LD_LIBRARY_PATH cannot shadow the pinned cuBLAS; and no path from the build machine."""
    for elf in elf_files(unpacked):
        _, rpath, runpath = dynamic(elf)
        where = elf.parent.relative_to(unpacked).as_posix()
        if where == "lib" and elf.name != "libstdc++.so.6":
            continue
        assert runpath is None, f"{elf.name} has a DT_RUNPATH"
        assert rpath == EXPECTED_RPATH[where], f"{elf.relative_to(unpacked)}: {rpath!r}"


def test_bundled_libstdcxx_covers_every_binary(unpacked: Path, linux_tarball: None) -> None:
    """The bundled C++ runtime provides every GLIBCXX/CXXABI version the binaries ask for."""
    provided = subprocess.check_output(["objdump", "-T", str(unpacked / "lib/libstdc++.so.6")], text=True)
    have = set(re.findall(r"((?:GLIBCXX|CXXABI)_\d+(?:\.\d+)*)", provided))
    for elf in elf_files(unpacked):
        if elf.parent.name == "lib":
            continue
        symbols = subprocess.check_output(["objdump", "-T", str(elf)], text=True)
        want = set(re.findall(r"((?:GLIBCXX|CXXABI)_\d+(?:\.\d+)*)", symbols))
        assert want <= have, f"{elf.name} needs {sorted(want - have)}"


def expected_sass(archs: list[str]) -> set[str]:
    """What upstream's build.sh compiles each listed capability to: 90 always as sm_90a (its wgmma kernels)."""
    return {"90a" if a == "90" else a for a in archs}


def test_ports_carry_sass_for_every_listed_arch(unpacked: Path, manifest: dict, linux_tarball: None) -> None:
    """Native code for each card the variant lists (sm_100a too: the B200's tcgen05 kernels), and PTX of
    the last, plain, for cards newer still."""
    for binary in (unpacked / "bin").iterdir():
        # Count a cubin only if it holds kernels: each link also leaves an empty device-link stub per
        # architecture, the one for 9.0 as plain sm_90 beside the sm_90a code.
        usage = subprocess.check_output(["cuobjdump", "-res-usage", str(binary)], text=True)
        found = {
            arch
            for block in usage.split("Fatbin elf code:")
            if (m := re.search(r"arch = sm_(\d+a?)\b", block)) and re.search(r"^\s*Function ", block, flags=re.M)
            for arch in [m.group(1)]
        }
        assert found == expected_sass(manifest["archs"]), f"{binary.name}: SASS for {sorted(found)}"
        ptx = subprocess.check_output(["cuobjdump", "--list-ptx", str(binary)], text=True)
        assert set(re.findall(r"\.sm_(\d+a?)\.", ptx)) == {manifest["archs"][-1]}, f"{binary.name}: {ptx}"


def test_af3_was_built_with_the_save_pde_patch(unpacked: Path, manifest: dict) -> None:
    """No GPU needed: the patched flag parser's literal is in the binary (it once shipped unpatched)."""
    assert "0001-af3-save-pde.patch" in manifest["patches"]
    assert b"--save-pde" in (unpacked / "bin/cf-af3").read_bytes()


def test_cubin_listing_covers_every_port_and_arch(tarball_path: Path, manifest: dict, tmp_path: Path, linux_tarball: None) -> None:
    """scripts/cubins.sh lists every port's cubins for every arch, and a tarball compares equal to its listing.

    The listing is what a release publishes for rebuilds to be checked against.
    """
    script = ROOT / "scripts/cubins.sh"
    listing = subprocess.check_output(["bash", str(script), str(tarball_path)], text=True)
    rows = [line.split("  ", 1) for line in listing.splitlines()]
    assert rows and all(re.fullmatch(r"[0-9a-f]{64}", sha) for sha, _ in rows)
    names = [name for _, name in rows]
    assert names == sorted(names)
    for port in manifest["ports"]:
        archs = {m.group(1) for name in names if (m := re.fullmatch(rf"cf-{port}/cf-{port}\.\d+\.sm_(\w+)\.cubin", name))}
        expected = {"90a" if a == "90" else a for a in manifest["archs"]}
        assert expected <= archs, f"cf-{port}: no cubin for {sorted(expected - archs)}"
    saved = tmp_path / "listing.txt"
    saved.write_text(listing)
    same = subprocess.run(["bash", str(script), str(tarball_path), str(saved)], capture_output=True, text=True)
    assert same.returncode == 0, same.stderr
    saved.write_text(listing.replace(rows[0][0], "0" * 64, 1))
    changed = subprocess.run(["bash", str(script), str(tarball_path), str(saved)], capture_output=True, text=True)
    assert changed.returncode == 1 and "differs" in changed.stderr


def test_bundled_libzstd_has_what_the_ports_dlopen(unpacked: Path, linux_tarball: None) -> None:
    """The ports dlopen libzstd.so.1 for af3-any-model's *.bin.zst weights (af3/src/common.cuh) and bcif.zst
    inputs (cpp/featurise/zstd.h), and look up these symbols; a host libzstd is never needed."""
    lib = unpacked / "lib/libzstd.so.1"
    soname = re.search(r"SONAME\s+(\S+)", subprocess.check_output(["objdump", "-p", str(lib)], text=True))
    assert soname and soname.group(1) == "libzstd.so.1"
    exported = subprocess.check_output(["objdump", "-T", str(lib)], text=True)
    for symbol in ("ZSTD_createDStream", "ZSTD_initDStream", "ZSTD_decompressStream", "ZSTD_isError",
                   "ZSTD_getErrorName", "ZSTD_freeDStream", "ZSTD_decompress", "ZSTD_getFrameContentSize"):
        assert re.search(rf"\s{symbol}$", exported, flags=re.M), f"libzstd.so.1 does not export {symbol}"


# A user's or a cluster's path, on any machine: what no tarball may carry. conda-forge's own build paths
# (/home/conda/feedstock_root/..., in the bundled libstdc++ and libgcc_s) name no one and are allowed.
PERSONAL_PATH = re.compile(rb"/(?:home/(?!conda/feedstock_root/)[\w.-]+|Users/[\w.-]+|scratch/users|scratch/groups|oak/stanford|raid/projects|large_storage|mnt/home)\b[^\x00\s\"',]*")


def test_carries_no_path_from_the_build_machine(unpacked: Path) -> None:
    """No file names a user's or cluster's path: this machine's home, toolchain prefix or checkout, or any
    PERSONAL_PATH (a release is built where its tests run, so the first catches what the second misses).

    nvlink records its -L paths in the fatbin for sm_100 and newer, so build.sh runs the toolchain through
    the fixed /tmp/localfold-binaries-build/toolchain-<variant>-<platform>; those must be the only ones.
    """
    machine = {str(Path.home()), sys.prefix, os.path.realpath(sys.prefix), str(ROOT), os.path.realpath(ROOT)}
    machine = {p.encode() for p in machine if len(p) > 4}
    for path in unpacked.rglob("*"):
        if path.is_file() and not path.is_symlink():
            data = path.read_bytes()
            found = sorted(p.decode() for p in machine if p in data)
            assert not found, f"{path.relative_to(unpacked)} carries {found}"
            personal = sorted({m.decode() for m in PERSONAL_PATH.findall(data)})
            assert not personal, f"{path.relative_to(unpacked)} carries {personal[:5]}"
            for flags in re.findall(rb"-L (\S+) -cpu-arch", data):
                for where in flags.decode().split(","):
                    assert where.startswith("/tmp/localfold-binaries-build/toolchain-"), f"{path.name}: -L {where}"


# ---- darwin-arm64 (colabfold-metal)

MACH_O_MAGIC = {b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe"}   # (64-bit, and universal: neither may be another arch)


def mach_o_files(unpacked: Path) -> list[Path]:
    found = [p for p in unpacked.rglob("*") if p.is_file() and not p.is_symlink() and p.read_bytes()[:4] in MACH_O_MAGIC]
    assert found, "no Mach-O file in the tarball"
    return found


def test_mach_o_files_are_arm64_only(unpacked: Path, manifest: dict, darwin_tarball: None) -> None:
    expected = {f"bin/cf-{p}" for p in manifest["ports"]} | {"cpp/featurise/featurise"}
    files = mach_o_files(unpacked)
    assert {f.relative_to(unpacked).as_posix() for f in files} == expected
    for f in files:
        archs = subprocess.check_output(["lipo", "-archs", str(f)], text=True).split()
        assert archs == ["arm64"], f"{f.relative_to(unpacked)} is {archs}"


def test_links_only_the_system(unpacked: Path, darwin_tarball: None) -> None:
    """Every library a binary loads is the system's: no lib/ ships, and zstd's decoder is linked in statically."""
    assert not (unpacked / "lib").exists()
    for f in mach_o_files(unpacked):
        listed = subprocess.check_output(["otool", "-L", str(f)], text=True).splitlines()[1:]
        libraries = [line.split(" (compatibility")[0].strip() for line in listed]
        stray = [lib for lib in libraries if not lib.startswith(("/System/", "/usr/lib/"))]
        assert libraries and not stray, f"{f.relative_to(unpacked)} loads {stray}"


def test_deployment_target_is_the_variants(unpacked: Path, manifest: dict, darwin_tarball: None) -> None:
    """LC_BUILD_VERSION's minos is min_macos: the oldest macOS the binaries start on (Metal 3.0's, 13.0)."""
    for f in mach_o_files(unpacked):
        commands = subprocess.check_output(["otool", "-l", str(f)], text=True)
        versions = re.findall(r"cmd LC_BUILD_VERSION\n.*?\n\s+platform (\d+)\n\s+minos (\S+)", commands, flags=re.S)
        assert versions == [("1", manifest["min_macos"])], f"{f.relative_to(unpacked)}: (platform, minos) {versions}"
        assert "LC_VERSION_MIN_MACOSX" not in commands


def test_signatures_verify(unpacked: Path, darwin_tarball: None) -> None:
    """arm64 macOS refuses to run a binary whose signature does not verify (an edit after the link breaks it)."""
    for f in mach_o_files(unpacked):
        result = subprocess.run(["codesign", "--verify", "--strict", "--verbose", str(f)], capture_output=True, text=True)
        assert result.returncode == 0, f"{f.relative_to(unpacked)}: {result.stderr}"


def test_members_carry_nothing_of_the_build_machine(tarball_path: Path, darwin_tarball: None) -> None:
    """No member carries an xattr (com.apple.quarantine would quarantine every binary unpacked), an AppleDouble
    file, or its builder's user and group."""
    import tarfile

    with tarfile.open(tarball_path) as tar:
        for member in tar.getmembers():
            assert not Path(member.name).name.startswith("._"), member.name
            xattrs = [k for k in member.pax_headers if "xattr" in k.lower()]
            assert not xattrs, f"{member.name} carries {xattrs}"
            owner = (member.uid, member.gid, member.uname, member.gname)
            assert owner == (0, 0, "", ""), f"{member.name} is owned by {owner}"


def test_embedded_kernel_sources_are_named_relative(unpacked: Path, darwin_tarball: None) -> None:
    """The ports embed their Metal source, each file headed by its path (patches/metal/0002: relative)."""
    for port in (unpacked / "bin").iterdir():
        names = set(re.findall(rb"// ---- (\S+)", port.read_bytes()))
        assert names, f"{port.name} embeds no kernel source"
        assert all(not n.startswith(b"/") and b".." not in n for n in names), f"{port.name}: {sorted(names)}"
