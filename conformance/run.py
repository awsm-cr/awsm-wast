#!/usr/bin/env python3
"""Checks the script parser against the official WebAssembly testsuite, and the
scripts with threads of the threads proposal.

Every script must parse, and to the same commands, values and
modules that `wasm-tools json-from-wast` finds in it. There is no list of
known failures: any failure fails the run.

Usage: run.py CHECKER [--work DIR] [-j N], where CHECKER is built from
conformance/parse.cr. Needs `wasm-tools` on PATH or in WASM_TOOLS.
"""
import argparse, concurrent.futures as cf, glob, json, os, shutil, subprocess, sys
HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = ("spec", "7296ef2a49f97948933a429d754ef3beb4a132ac")
THREADS = ("threads", "cc535ada1aa21cfaa3cabf3ac73b89acef78a0a0")

def sh(*a): subprocess.run(a, check=True)

def fetch(work, repository, ref):
    d = os.path.join(work, repository)
    if not os.path.isdir(os.path.join(d, ".git")):
        os.makedirs(d, exist_ok=True); sh("git", "init", "-q", d)
        sh("git", "-C", d, "remote", "add", "origin", f"https://github.com/WebAssembly/{repository}.git")
    if subprocess.run(["git", "-C", d, "cat-file", "-e", ref], stderr=subprocess.DEVNULL).returncode:
        sh("git", "-C", d, "fetch", "-q", "--depth", "1", "origin", ref)
    sh("git", "-C", d, "checkout", "-q", "--force", ref)
    return os.path.join(d, "test", "core")

def main():
    a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    a.add_argument("checker"); a.add_argument("--work", default=os.path.join(HERE, ".work"))
    a.add_argument("-j", type=int, default=os.cpu_count()); o = a.parse_args()
    tools = os.environ.get("WASM_TOOLS") or shutil.which("wasm-tools") or sys.exit("wasm-tools not found")
    core, threads = fetch(o.work, *SPEC), os.path.join(fetch(o.work, *THREADS), "threads"); pool = cf.ThreadPoolExecutor(o.j)
    def convert(wast):
        d = os.path.join(o.work, "json", os.path.relpath(wast, o.work)[:-5].replace(os.sep, "_")); j = os.path.join(d, "t.json")
        if not os.path.exists(j):
            os.makedirs(d, exist_ok=True)
            sh(tools, "json-from-wast", wast, "-o", j + ".tmp", "--wasm-dir", d); os.rename(j + ".tmp", j)
        return j
    scripts = [s for d in (core, threads) for s in sorted(glob.glob(d + "/**/*.wast", recursive=True))]
    requests = "".join(f"{wast}\t{j}\n" for wast, j in zip(scripts, pool.map(convert, scripts)))
    r = subprocess.run([o.checker], input=requests, stdout=subprocess.PIPE, text=True, timeout=300)
    *failures, last = r.stdout.splitlines() or [""]
    if r.returncode or not last.startswith(f"done {len(scripts)} "): failures += [last, f"checker exited early with {r.returncode}"]
    for f in failures[:50]: print("FAIL", f.replace(o.work + os.sep, ""))
    print(f"{len(scripts)} scripts with {last.split()[-1]} commands, {len(failures)} failures")
    return 1 if failures or not scripts else 0
sys.exit(main())
