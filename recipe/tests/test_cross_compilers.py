"""Test the embedded stage1 cross compilers (stdlib only, ASCII only)."""
import os
import platform
import struct
import subprocess
import sys

PREFIX = os.environ["PREFIX"]
BIN = os.path.join(PREFIX, "bin")
REQUIRE_RUN = os.environ.get("GHC_CROSS_TEST_REQUIRE_RUN") == "1"
VERSION = os.environ["GHC_VERSION"]
# Each cross compiler package tests only its own triplet
ONLY_TRIPLE = os.environ.get("GHC_CROSS_TRIPLE")
FAILED = []

# triplet -> (target arch in ghc --info, qemu binfmt arch)
if sys.platform.startswith("linux") and platform.machine() == "x86_64":
    NATIVE = "x86_64"
    TARGETS = {
        "aarch64-conda-linux-gnu": ("aarch64", "aarch64"),
        "powerpc64le-conda-linux-gnu": ("powerpc64le", "ppc64le"),
        "riscv64-conda-linux-gnu": ("riscv64", "riscv64"),
    }
elif sys.platform.startswith("linux") and platform.machine() == "aarch64":
    NATIVE = "aarch64"
    TARGETS = {
        "x86_64-conda-linux-gnu": ("x86_64", "x86_64"),
        "powerpc64le-conda-linux-gnu": ("powerpc64le", "ppc64le"),
        "riscv64-conda-linux-gnu": ("riscv64", "riscv64"),
    }
elif sys.platform == "darwin" and platform.machine() == "arm64":
    NATIVE = "aarch64"
    TARGETS = {"x86_64-apple-darwin13.4.0": ("x86_64", "x86_64")}
else:
    sys.exit("FAIL platform: no cross compilers expected on %s/%s"
             % (sys.platform, platform.machine()))


def report(name, ok, detail=""):
    print("%s %s%s" % ("PASS" if ok else "FAIL", name, (": " + detail) if detail else ""))
    sys.stdout.flush()
    if not ok:
        FAILED.append(name)


def check(name, func):
    try:
        report(name, True, func() or "")
    except Exception as exc:  # noqa: BLE001 - any failure is a test failure
        report(name, False, "%s: %s" % (type(exc).__name__, exc))


def run(cmd, **kwargs):
    res = subprocess.run(cmd, check=False, capture_output=True, text=True, **kwargs)
    if res.returncode != 0:
        print("=== FAILED %s (exit %d) stdout ===\n%s\n=== stderr ===\n%s\n=== end ===" % (cmd, res.returncode, res.stdout, res.stderr))
        sys.stdout.flush()
        raise RuntimeError("%s exited %d: %s" % (cmd, res.returncode, (res.stderr or res.stdout)[-600:]))
    return res.stdout


def target_platform(ghc):
    for line in run([ghc, "--info"]).splitlines():
        if '"Target platform"' in line:
            return line.rsplit(",", 1)[1].strip().strip('(),"')
    raise RuntimeError("no Target platform field in ghc --info")


def check_tools(triplet):
    for tool in ("ghc", "ghc-pkg", "hsc2hs"):
        path = os.path.join(BIN, "%s-%s" % (triplet, tool))
        real = os.path.realpath(path)
        if not (os.path.exists(real) and os.access(real, os.X_OK)):
            raise RuntimeError("%s -> %s missing or not executable" % (path, real))


def check_files(triplet):
    # globs do not follow symlinks: check the real settings path
    paths = [
        os.path.join(BIN, "%s-hp2ps" % triplet),
        os.path.join(BIN, "%s-ghc-%s" % (triplet, VERSION)),
        os.path.join(BIN, "%s-ghc-pkg-%s" % (triplet, VERSION)),
        os.path.join(PREFIX, "lib", "ghc-cross-compilers", triplet, "lib",
                     "ghc-" + VERSION, "lib", "settings"),
    ]
    for kind in ("activate", "deactivate"):
        paths.append(os.path.join(PREFIX, "etc", "conda", kind + ".d",
                                  "ghc-cross-%s.sh" % triplet))
    missing = [p for p in paths if not os.path.exists(os.path.realpath(p))]
    if missing:
        raise RuntimeError("missing: %s" % ", ".join(missing))


def check_info(triplet, arch):
    plat = target_platform(os.path.join(BIN, triplet + "-ghc"))
    if not plat.startswith(arch + "-"):
        raise RuntimeError("Target platform %r does not start with %s-" % (plat, arch))
    return plat


def check_pkg(triplet):
    pkg = os.path.join(BIN, triplet + "-ghc-pkg")
    if not any(line.strip() == "base" or line.strip().startswith("base-")
               for line in run([pkg, "list"]).splitlines()):
        raise RuntimeError("base not registered")
    run([pkg, "recache"])
    run([pkg, "list", "--simple-output"])
    base_id = run([pkg, "field", "base", "id", "--simple-output"]).strip()
    print("base id: %s" % base_id)
    if base_id.endswith("-inplace"):
        raise RuntimeError("base unit id %s is -inplace (hash_unit_ids not applied)" % base_id)
    ids = run([pkg, "field", "*", "id", "--simple-output"]).split()
    bad = [i for i in ids if i.endswith("-inplace")]
    if bad:
        raise RuntimeError("-inplace unit ids registered: %s" % ", ".join(bad))
    return base_id


def read_header(path):
    with open(path, "rb") as handle:
        return handle.read(32)


def check_header(path, arch):
    head = read_header(path)
    if head[:4] == b"\x7fELF":
        if head[4] != 2 or head[5] != 1:
            raise RuntimeError("not 64-bit little-endian ELF")
        machine = struct.unpack_from("<H", head, 18)[0]
        want = {"aarch64": 183, "powerpc64le": 21, "riscv64": 243, "x86_64": 62}[arch]
        if machine != want:
            raise RuntimeError("ELF e_machine %d, expected %d" % (machine, want))
        return "ELF e_machine=%d" % machine
    magic, cputype = struct.unpack_from("<II", head, 0)
    if magic != 0xFEEDFACF or arch != "x86_64" or cputype != 0x01000007:
        raise RuntimeError("unexpected header magic=%#x cputype=%#x" % (magic, cputype))
    return "Mach-O x86_64"


def emulation(qarch):
    """Return (available, description)."""
    if sys.platform == "darwin":
        try:
            subprocess.run(["arch", "-x86_64", "/usr/bin/true"], check=True, capture_output=True)
        except (OSError, subprocess.CalledProcessError):
            return False, "no rosetta"
        return True, "rosetta"
    root = "/proc/sys/fs/binfmt_misc"
    names = sorted(n for n in (os.listdir(root) if os.path.isdir(root) else []) if "qemu-" + qarch in n)
    for name in names:
        with open(os.path.join(root, name)) as handle:
            if handle.readline().strip() == "enabled":
                return True, "binfmt " + name
    return False, "no enabled binfmt entry (found: %s)" % (names or "none")


def check_hello(triplet, arch, qarch):
    ghc = os.path.join(BIN, triplet + "-ghc")
    hello = "Hello from " + triplet
    with open("Hello.hs", "w") as handle:
        handle.write('main :: IO ()\nmain = putStrLn "%s"\n' % hello)
    exe = "hello-" + arch
    run([ghc, "Hello.hs", "-o", exe])
    check("%s header" % triplet, lambda: check_header(exe, arch))
    ok, why = emulation(qarch)
    if not ok:
        if REQUIRE_RUN:
            report("%s run" % triplet, False, "SKIP not allowed (GHC_CROSS_TEST_REQUIRE_RUN=1): " + why)
        else:
            print("SKIP run: no binfmt/rosetta for %s (%s)" % (arch, why))
        return
    env = dict(os.environ, QEMU_LD_PREFIX=os.path.join(PREFIX, triplet, "sysroot"))
    out = run([os.path.abspath(exe)], env=env).strip()
    if out != hello:
        raise RuntimeError("stdout %r != %r" % (out, hello))
    return why


def main():
    # The native compiler is a separate package: only checked when installed
    if os.path.exists(os.path.join(BIN, "ghc")):
        check("native ghc not shadowed", lambda: check_native())
    for triplet, (arch, qarch) in TARGETS.items():
        if ONLY_TRIPLE and triplet != ONLY_TRIPLE:
            continue
        check("%s tools" % triplet, lambda: check_tools(triplet))
        check("%s files" % triplet, lambda: check_files(triplet))
        check("%s --info" % triplet, lambda: check_info(triplet, arch))
        check("%s ghc-pkg" % triplet, lambda: check_pkg(triplet))
        check("%s compile+run" % triplet, lambda: check_hello(triplet, arch, qarch))
    if FAILED:
        sys.exit("FAILED: %s" % ", ".join(FAILED))
    print("All cross compiler checks passed")


def check_native():
    plat = target_platform(os.path.join(BIN, "ghc"))
    if not plat.startswith(NATIVE + "-"):
        raise RuntimeError("bin/ghc targets %r, expected %s" % (plat, NATIVE))
    return plat


main()
