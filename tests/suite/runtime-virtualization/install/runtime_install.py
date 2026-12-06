#!/usr/bin/env python3
"""Small live-installer vendor selection and receipt helper; no shared cache."""

import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tarfile


def command(argv):
    return subprocess.check_output(argv, text=True, stderr=subprocess.STDOUT).strip()


def download(url, destination):
    subprocess.run(
        ["curl", "--fail", "--location", "--proto", "=https", "--proto-redir", "=https",
         "--show-error", "--connect-timeout", "20",
         "--max-time", "300", "--retry", "2", "--retry-max-time", "600",
         "--output", str(destination), url], check=True,
    )


def digest(path, algorithm="sha256"):
    h = hashlib.new(algorithm)
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def verify(path, expected, algorithm="sha256"):
    if not re.fullmatch(r"[0-9a-fA-F]{%d}" % (hashlib.new(algorithm).digest_size * 2), expected):
        raise ValueError("invalid vendor checksum")
    actual = digest(path, algorithm)
    if actual.lower() != expected.lower():
        raise ValueError(f"{algorithm} mismatch for {path.name}")
    return actual


def select_node(releases):
    candidates = [r for r in releases if re.fullmatch(r"v24\.\d+\.\d+", r["version"])
                  and r.get("lts") and "linux-x64" in r.get("files", [])]
    if not candidates:
        raise ValueError("no stable Node 24 LTS Linux x64 release")
    return max(candidates, key=lambda r: tuple(map(int, r["version"][1:].split("."))))


def select_graal(releases):
    for release in sorted(releases, key=lambda r: r.get("published_at") or "", reverse=True):
        if release.get("draft") or release.get("prerelease"):
            continue
        assets = {a["name"]: a["browser_download_url"] for a in release.get("assets", [])}
        for name, url in assets.items():
            if (re.match(r"^graalvm-community-jdk-25[._i-]", name)
                    and name.endswith("_linux-x64_bin.tar.gz") and name + ".sha256" in assets):
                return {"release": release["tag_name"], "archive": name, "url": url,
                        "checksum_url": assets[name + ".sha256"]}
    raise ValueError("no stable Graal CE Java 25 Linux x64 archive with checksum")


def select_dotnet(metadata, version):
    for release in metadata["releases"]:
        runtime = release.get("runtime", {})
        if runtime.get("version") == version:
            for entry in runtime["files"]:
                if entry["name"] == "dotnet-runtime-linux-x64.tar.gz" and entry["rid"] == "linux-x64":
                    return entry
    raise ValueError(f"no exact .NET {version} Linux x64 runtime")


def extract(archive, destination, strip_root=True):
    destination.mkdir()
    with tarfile.open(archive) as source:
        # Vendor archives are authenticated first. The data filter additionally
        # rejects paths/symlinks escaping the private installation directory.
        source.extractall(destination, filter="data")
    if strip_root:
        entries = list(destination.iterdir())
        if len(entries) != 1 or not entries[0].is_dir():
            raise ValueError("unexpected vendor archive layout")
        root = entries[0]
        for entry in root.iterdir():
            entry.rename(destination / entry.name)
        root.rmdir()


def tool(path):
    p = Path(path).resolve(strict=True)
    if not p.is_file() or not os.access(p, os.X_OK):
        raise ValueError(f"not an executable: {p}")
    return str(p)


def java_entry(runtime_id, home, native=False):
    tools = {name: tool(home / "bin" / name) for name in ("java", "javac", "jar")}
    output = command([tools["java"], "-XshowSettings:properties", "-version"])
    match = re.search(r"^\s*java.version = (\S+)\s*$", output, re.MULTILINE)
    if not match:
        raise ValueError("Java did not report java.version")
    if native:
        tools["native-image"] = tool(home / "bin/native-image")
        output += "\n" + command([tools["native-image"], "--version"])
    return {"id": runtime_id, "version": match[1], "tools": tools, "version_output": output}


def package_files(distro, package):
    argv = ["dpkg-query", "-L", package] if distro == "ubuntu" else ["pacman", "-Qlq", package]
    return command(argv).splitlines()


def java_home(distro, package):
    paths = [Path(p) for p in package_files(distro, package) if p.endswith("/bin/javac")]
    if len(paths) != 1:
        raise ValueError(f"expected one javac in {package}, got {paths}")
    return paths[0].parent.parent


def dotnet_entry(runtime_id, host, required_major=None, exact=None):
    host = tool(host)
    output = command([host, "--list-runtimes"])
    versions = re.findall(r"^Microsoft\.NETCore\.App (\d+\.\d+\.\d+) \[", output, re.MULTILINE)
    versions = [v for v in versions if required_major is None or v.split(".")[0] == str(required_major)]
    if exact:
        versions = [v for v in versions if v == exact]
    if not versions:
        raise ValueError(f"required runtime not installed for {runtime_id}")
    version = max(versions, key=lambda v: tuple(map(int, v.split("."))))
    return {"id": runtime_id, "version": version, "tools": {"dotnet": host}, "version_output": output}


def beam_entry():
    tools = {name: tool(shutil.which(name)) for name in ("erl", "erlc")}
    output = command([
        tools["erl"], "-noshell", "-noinput", "-eval",
        'io:format("~s~n~s~n~s~n", [erlang:system_info(version), '
        'erlang:system_info(otp_release), code:root_dir()]), halt().',
    ])
    values = output.splitlines()
    if len(values) != 3 or not all(values) or not Path(values[2]).is_absolute():
        raise ValueError("BEAM did not report ERTS, OTP release and installed root")
    erts_version, otp_release, root = values
    # otp_release is only the major. A missing installed patch-version file
    # must not turn that major or the ERTS version into an invented OTP patch.
    version_file = Path(root) / "releases" / otp_release / "OTP_VERSION"
    otp_full_version = (version_file.read_text().strip() or None) if version_file.is_file() else None
    return {"id": "beam", "version": erts_version, "otp_release": otp_release,
            "otp_full_version": otp_full_version, "tools": tools, "version_output": output}


def os_release_receipt():
    release = platform.freedesktop_os_release()
    return {key: release.get(key) for key in ("ID", "VERSION_ID", "VERSION_CODENAME", "PRETTY_NAME")}


def make_receipt(distro, family, prefix, runtimes, os_release):
    ids = set()
    for runtime in runtimes:
        if runtime["id"] in ids or not runtime["version"] or not runtime["version_output"]:
            raise ValueError("duplicate or incomplete runtime receipt")
        ids.add(runtime["id"])
        if not runtime["tools"] or any(not Path(p).is_absolute() for p in runtime["tools"].values()):
            raise ValueError("runtime tools must be absolute paths")
    return {"distro": distro, "family": family, "prefix": str(prefix), "architecture": "x86_64",
            "os_release": os_release,
            "runtimes": runtimes, "receipts": {name: str(prefix / f"{name}.txt")
                                               for name in ("packages", "repositories", "vendors")}}


def install(distro, family, prefix):
    prefix = prefix.resolve(strict=True)
    downloads = prefix / "downloads"
    downloads.mkdir()
    vendors = []
    runtimes = []
    os_release = os_release_receipt()
    ubuntu_compat = distro == "ubuntu" and os_release["VERSION_ID"] == "24.04"
    os.environ.update(DOTNET_CLI_TELEMETRY_OPTOUT="1", DOTNET_SKIP_FIRST_TIME_EXPERIENCE="1")
    if distro == "ubuntu":
        packages = command(["dpkg-query", "-W", "-f=${Package}\t${Version}\t${Architecture}\n"])
        repositories = command(["apt-cache", "policy"])
        for path in [Path("/etc/apt/sources.list"), *Path("/etc/apt/sources.list.d").glob("*")]:
            if path.is_file():
                repositories += f"\n# {path}\n" + path.read_text()
    else:
        packages = command(["pacman", "-Q"])
        repositories = command(["pacman-conf"])
        repositories += "\n# mirrorlist\n" + Path("/etc/pacman.d/mirrorlist").read_text()
    (prefix / "packages.txt").write_text(packages + "\n")
    (prefix / "repositories.txt").write_text(repositories + "\n")
    (prefix / "vendors.txt").write_text("[]\n")

    def metadata(url, name):
        path = downloads / name
        download(url, path)
        return json.loads(path.read_text())

    if family in ("dotnet", "dotnet-regression"):
        host = shutil.which("dotnet")
        sdk_output = command([host, "--version"])
        runtimes.append({"id": "dotnet-sdk", "version": sdk_output, "tools": {"dotnet": tool(host)},
                         "version_output": command([host, "--info"])})
        if family == "dotnet":
            runtimes.append(dotnet_entry("dotnet-current", host, 10 if distro == "ubuntu" else None))
        else:
            url = "https://builds.dotnet.microsoft.com/dotnet/release-metadata/10.0/releases.json"
            data = metadata(url, "dotnet-releases.json")
            for version in ("10.0.11", "10.0.12"):
                entry = select_dotnet(data, version)
                archive = downloads / f"dotnet-{version}.tar.gz"
                download(entry["url"], archive)
                checksum = verify(archive, entry["hash"], "sha512")
                home = prefix / f"dotnet-{version}"
                extract(archive, home, strip_root=False)
                vendors.append({"runtime": f"dotnet-{version}", "metadata_url": url,
                                "url": entry["url"], "sha512": checksum})
                runtimes.append(dotnet_entry(f"dotnet-{version}", home / "dotnet", exact=version))
    elif family == "hotspot":
        tracks = [("hotspot-21", "openjdk-21-jdk-headless"), ("hotspot-25", "openjdk-25-jdk-headless")] \
            if distro == "ubuntu" else [("hotspot-current", "jdk-openjdk")]
        for runtime_id, package in tracks:
            runtimes.append(java_entry(runtime_id, java_home(distro, package)))
    elif family in ("graal-jvm", "native-image"):
        url = "https://api.github.com/repos/graalvm/graalvm-ce-builds/releases?per_page=100"
        release = select_graal(metadata(url, "graal-releases.json"))
        archive = downloads / release["archive"]
        checksum_file = downloads / (release["archive"] + ".sha256")
        download(release["url"], archive)
        download(release["checksum_url"], checksum_file)
        checksum = verify(archive, checksum_file.read_text().split()[0])
        home = prefix / "graalvm"
        extract(archive, home)
        entry = java_entry(family, home, native=True)
        if not entry["version"].startswith("25."):
            raise ValueError("Graal CE archive is not the selected Java 25 track")
        runtimes.append(entry)
        vendors.append({**release, "metadata_url": url, "sha256": checksum})
    elif family == "node":
        if ubuntu_compat:
            url = "https://nodejs.org/dist/index.json"
            release = select_node(metadata(url, "node-releases.json"))
            base = f"https://nodejs.org/dist/{release['version']}"
            filename = f"node-{release['version']}-linux-x64.tar.xz"
            archive, signature, keyring = (downloads / n for n in (filename, "SHASUMS256.txt.asc", "node-keys.kbx"))
            key_url = "https://github.com/nodejs/release-keys/raw/refs/heads/main/gpg/pubring.kbx"
            download(key_url, keyring)
            download(base + "/SHASUMS256.txt.asc", signature)
            sums = downloads / "SHASUMS256.txt"
            subprocess.run(["gpgv", "--keyring", str(keyring), "--output", str(sums), str(signature)], check=True)
            checksums = {line.split()[1].lstrip("*"): line.split()[0]
                         for line in sums.read_text().splitlines() if len(line.split()) == 2}
            download(base + "/" + filename, archive)
            checksum = verify(archive, checksums[filename])
            home = prefix / "node"
            extract(archive, home)
            executable = tool(home / "bin/node")
            vendors.append({"metadata_url": url, "version": release["version"], "url": base + "/" + filename,
                            "sha256": checksum, "signed_checksums_url": base + "/SHASUMS256.txt.asc",
                            "keyring_url": key_url, "keyring_sha256": digest(keyring)})
        else:
            executable = tool(shutil.which("node"))
        version = command([executable, "-p", "process.versions.node"])
        if ubuntu_compat and not version.startswith("24."):
            raise ValueError("required Node 24 track not installed")
        runtimes.append({"id": "node", "version": version, "tools": {"node": executable},
                         "version_output": command([executable, "-p", "JSON.stringify(process.versions)"])})
    elif family == "go":
        executable = tool("/usr/lib/go-1.26/bin/go" if ubuntu_compat else shutil.which("go"))
        output = command([executable, "version"])
        version = output.split()[2]
        if ubuntu_compat and not version.startswith("go1.26."):
            raise ValueError("required Go 1.26 track not installed")
        runtimes.append({"id": "go", "version": version, "tools": {"go": executable}, "version_output": output})
    elif family == "beam":
        runtimes.append(beam_entry())
    elif family == "interfaces":
        executable = tool(shutil.which("cc"))
        output = command([executable, "--version"])
        runtimes.append({"id": "interfaces", "version": output.splitlines()[0], "tools": {"cc": executable},
                         "version_output": output})
    else:
        raise ValueError("unknown runtime family")
    (prefix / "vendors.txt").write_text(json.dumps(vendors, indent=2) + "\n")
    receipt = make_receipt(distro, family, prefix, runtimes, os_release)
    temporary = prefix / "install.json.tmp"
    temporary.write_text(json.dumps(receipt, indent=2) + "\n")
    temporary.rename(prefix / "install.json")


if __name__ == "__main__":
    install(sys.argv[1], sys.argv[2], Path(sys.argv[3]))
