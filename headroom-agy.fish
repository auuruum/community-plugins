#!/usr/bin/env fish
# Headroom PR #1911 • Noctalia community 0.3.2 → test build 0.3.3
# fish headroom-agy.fish [--check | --restore]
# Requires Linux, Fish, Python 3.9+, running Noctalia and a signed-in agy CLI.
# No sudo. Downloads only the four files changed in the pinned commit.
set -lx AGY_CLI_DISABLE_AUTO_UPDATE true
python3 -I -c '
import datetime as dt, hashlib, json, os, pathlib, shutil, subprocess, sys, tempfile, time, urllib.request
P = pathlib.Path
mode = sys.argv[1:]
if mode not in ([], ["--check"], ["--restore"]):
    sys.exit("Usage: fish headroom-agy.fish [--check | --restore]")
if os.geteuid() == 0:
    sys.exit("Run as your desktop user, without sudo.")
root = P(os.environ.get("XDG_STATE_HOME") or P.home()/".local/state")
plugin = root/"noctalia/plugins/materialized/community/headroom"
cache = root/"noctalia/plugins/data/ayagmar/headroom/cache.json"
backup = root/"headroom-agy-1911/original"
commit = "1255639492a6d467aeef56484e1a47175b1a9afe"
url = "https://raw.githubusercontent.com/auuruum/community-plugins/"+commit+"/headroom/"
# Stock SHA256, then patched SHA256. Reject unknown or locally edited files.
files = {
 "README.md": ("a56302aefb058db22fef387f2cd5abe4b0a6287c9756f7af4683020ec516e425","567bc0dc28f06762c0045288e039c8b1dc8915db57912c1a1cbe0a6218e4145e"),
 "tests/providers_spec.luau": ("11f5f06d7924fc5cc78ef346cb02517591067623e2f9b81161667d98447f61bb","4619c9e014641528526a3bf5b43484d89f0c4a111316a6dd9ddf225f5e40e92f"),
 "providers/antigravity/init.luau": ("531db36f4b8b999714faa11b7514baaaa29ccdc223218df7e21b53daabc5b7bc","c238cdc245e348a2a2611bd8e041dbcdbb1f23cab419ad209d65366a791953df"),
 "plugin.toml": ("9a21abf1f76c28811f2e44a678e3212c4662284dd76cbadcbb2c1a409c3e849e","c093f692c8a69f3edc885a23f964f14008239d406b8857d45db7a7f6a2505cbb")
}
def sha(data):
    return hashlib.sha256(data).hexdigest()
def run(*args):
    return subprocess.check_output(args, timeout=25, text=True, stderr=subprocess.DEVNULL)
def usage():
    cli = shutil.which("agy") or str(P.home()/".local/bin/agy")
    data = json.loads(run(cli,"usage","--json"))
    if data.get("status") != "SUCCESS":
        sys.exit("Run agy login and verify agy usage --json first.")
    expected = {}
    for group in data["command"]["data"]["groups"]:
        for b in group["buckets"]:
            if b.get("remaining_fraction") is None:
                continue
            reset = b.get("reset_time")
            stamp = int(dt.datetime.fromisoformat(reset.replace("Z","+00:00")).timestamp()) if reset else None
            expected[b["id"]] = (100*b["remaining_fraction"], stamp)
    if not expected:
        sys.exit("agy returned no usable quotas. No installation attempted.")
    return expected
def replace(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent,delete=False) as t:
        t.write(data)
    os.chmod(t.name,0o644)
    os.replace(t.name,path)
def install(restore):
    current = {}
    for name,pair in files.items():
        path = plugin/name
        if not path.is_file() or path.resolve()!=path:
            sys.exit("Missing file or symlink: "+str(path))
        current[name] = path.read_bytes()
        if sha(current[name]) not in pair:
            sys.exit("Unknown version or local edits in "+name+". Refusing to overwrite.")
    target = 0 if restore else 1
    if all(sha(data)==files[name][target] for name,data in current.items()):
        print("Already on the requested build.")
        return
    if not restore and not backup.exists():
        if any(sha(data)!=files[name][0] for name,data in current.items()):
            sys.exit("Mixed versions. Restore the original plugin first.")
        backup.parent.mkdir(parents=True,exist_ok=True)
        with tempfile.TemporaryDirectory(dir=backup.parent) as tmp:
            for name,data in current.items():
                dest = P(tmp)/"original"/name
                dest.parent.mkdir(parents=True,exist_ok=True)
                dest.write_bytes(data)
            (P(tmp)/"original").rename(backup)
    staged = {}
    for name,pair in files.items():
        original = (backup/name).read_bytes()
        if sha(original)!=pair[0]:
            sys.exit("Backup checksum mismatch: "+name)
        if restore:
            data = original
        else:
            with urllib.request.urlopen(url+name,timeout=15) as response:
                data = response.read(500000)
        if sha(data)!=pair[target]:
            sys.exit("Download checksum mismatch: "+name)
        staged[name]=data
    changed = []
    try:
        for name,data in staged.items():
            if (plugin/name).read_bytes()!=current[name]:
                raise RuntimeError("Plugin changed during installation")
            replace(plugin/name,data)
            changed.append(name)
        run("noctalia","plugins","lint",str(plugin))
    except BaseException:
        for name in reversed(changed):
            replace(plugin/name,current[name])
        raise
    print("Restored Headroom 0.3.2." if restore else "Installed Headroom 0.3.3. Backup: "+str(backup))
def snapshot():
    try:
        return json.loads(cache.read_text())["accounts"]["antigravity"]["snapshot"]
    except (FileNotFoundError, KeyError, TypeError, ValueError):
        return {}
def verify():
    old = snapshot().get("fetchedAt",0)
    print("Refreshing Headroom (up to 45 seconds)...",flush=True)
    start = time.monotonic()
    for attempt in range(2):
        run("noctalia","msg","plugin","ayagmar/headroom:poller","all","refresh")
        until = start + (18 if attempt==0 else 45)
        while time.monotonic()<until:
            s = snapshot()
            if s.get("fetchedAt",0)>old and s["fetchedAt"]>=time.time()-50:
                expected = usage()
                actual = {w["id"]:(100-w["usedPercent"],w.get("resetsAt")) for w in s["windows"]}
                ok = True
                for key in sorted(expected.keys() | actual.keys()):
                    a,b = expected.get(key),actual.get(key)
                    match = a and b and abs(a[0]-b[0])<0.01 and a[1]==b[1]
                    def show(x):
                        if not x: return "missing"
                        reset = dt.datetime.fromtimestamp(x[1]).strftime("%Y-%m-%d %H:%M") if x[1] else "-"
                        return f"{x[0]:.2f}% reset {reset}"
                    print(key, "AGY:",show(a),"Headroom:",show(b),"OK" if match else "DIFF")
                    if not match: ok=False
                if not ok:
                    sys.exit("DIFF: check Headroom > Antigravity > All models. Retry --check without active requests.")
                print("PASS: same windows, remaining quotas and reset times.")
                return
            time.sleep(0.5)
    sys.exit("No fresh snapshot. Enable Antigravity in Headroom, check agy login and retry --check.")
try:
    if mode==["--restore"]:
        install(True)
    else:
        usage()
        listing = run("noctalia","msg","plugins","list")
        if not any(line.startswith("ayagmar/headroom [community]") and line.endswith(" enabled") for line in listing.splitlines()):
            sys.exit("Enable Headroom in Noctalia > Settings > Plugins > Community first.")
        if not mode:
            install(False)
        verify()
except (OSError,ValueError,TypeError,KeyError,RuntimeError,subprocess.SubprocessError) as e:
    sys.exit("Error: "+str(e)+". Check Noctalia, Python 3.9+, agy usage --json and the network. Use --restore to roll back.")
' $argv
