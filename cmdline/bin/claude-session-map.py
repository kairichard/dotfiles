#!/usr/bin/env python3
"""Map live tmux panes to the Claude Code session running in them.

Used as a tmux-resurrect post-save hook: rewrites each claude pane's saved
command to `claude --resume <session-id>` so a restore reattaches the same
conversation instead of starting a fresh one.

Matching, in order of confidence:
  1. an explicit -r/--resume <uuid> already on the command line
  2. transcript's first entry timestamp ~= the claude process start (new session)
  3. newest unclaimed transcript written during the process lifetime (resumed)
"""
import calendar, glob, json, os, re, subprocess, sys, time

ENV = dict(os.environ, PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
SHELLS = {"-zsh","zsh","-bash","bash","-sh","sh","login"}

def sh(c): return subprocess.run(["/bin/bash","-c",c],capture_output=True,text=True,env=ENV).stdout

def encode(cwd):
    # Claude Code flattens /, _ and . to '-' when naming its project dir
    return cwd.replace("/","-").replace("_","-").replace(".","-")

def proc_table():
    """pid -> (ppid, args, start_epoch); one ps call for the whole tree."""
    out = sh("ps -eo pid=,ppid=,lstart=,args=")
    tbl = {}
    for line in out.split("\n"):
        f = line.split(None, 2)
        if len(f) < 3: continue
        try: pid, ppid = int(f[0]), int(f[1])
        except ValueError: continue
        rest = f[2]
        # lstart is a fixed 24-char "Www Mmm dd HH:MM:SS YYYY"
        ls, args = rest[:24].strip(), rest[24:].strip()
        try: st = time.mktime(time.strptime(ls, "%a %b %d %H:%M:%S %Y"))
        except Exception: st = None
        tbl[pid] = (ppid, args, st)
    return tbl

JOBS = ("uv","make","just","marimo","ssh","psql","mysql","sqlite3","htop","node","python","python3")

def find_job(tbl, root):
    """BFS the descendant tree for a restorable job that resurrect missed
    because it sits under a nested shell. claude wins over anything else."""
    kids = {}
    for pid,(ppid,_,_) in tbl.items(): kids.setdefault(ppid, []).append(pid)
    queue, seen, fallback = list(kids.get(root, [])), set(), None
    while queue:
        pid = queue.pop(0)
        if pid in seen: continue
        seen.add(pid)
        args = tbl.get(pid, (None,"",None))[1]
        parts = args.split()
        base = os.path.basename(parts[0]) if parts else ""
        if base == "claude" or args.startswith("claude"):
            return ("claude", pid, args, tbl[pid][2])
        if fallback is None and base in JOBS:
            fallback = ("job", pid, args, tbl[pid][2])
        queue.extend(kids.get(pid, []))
    return fallback

def find_claude(tbl, root):
    """BFS the whole descendant tree - claude is often under a nested shell."""
    kids = {}
    for pid,(ppid,_,_) in tbl.items(): kids.setdefault(ppid, []).append(pid)
    queue, seen = list(kids.get(root, [])), set()
    while queue:
        pid = queue.pop(0)
        if pid in seen: continue
        seen.add(pid)
        args = tbl.get(pid, (None,"",None))[1]
        base = os.path.basename(args.split()[0]) if args.split() else ""
        if base == "claude" or args.startswith("claude"):
            return pid, args, tbl[pid][2]
        queue.extend(kids.get(pid, []))
    return None

def first_ts(p):
    try:
        with open(p) as f:
            for line in f:
                try: d = json.loads(line)
                except Exception: continue
                if d.get("timestamp"):
                    return calendar.timegm(time.strptime(d["timestamp"][:19], "%Y-%m-%dT%H:%M:%S"))
    except Exception: pass
    return None

JOBMAP = {}

def build_map():
    JOBMAP.clear()
    tbl = proc_table()
    panes = sh("tmux list-panes -a -F "
               "'#{session_name}:#{window_index}.#{pane_index}|#{pane_pid}|#{pane_current_path}'").strip()
    cands = []
    for line in panes.split("\n"):
        q = line.split("|")
        if len(q) < 3: continue
        try: ppid = int(q[1])
        except ValueError: continue
        hit = find_job(tbl, ppid)
        if not hit: continue
        if hit[0] == "claude": cands.append((q[0], q[2], hit[2], hit[3]))
        else: JOBMAP[q[0]] = hit[2]
    out, used = {}, set()
    for pane, cwd, args, st in cands:
        m = re.search(r"(?:-r|--resume)\s+([0-9a-f-]{36})", args)
        if m: out[pane] = m.group(1); used.add(m.group(1))
    for pane, cwd, args, st in cands:
        if pane in out: continue
        best = bd = None
        for f in glob.glob(os.path.expanduser("~/.claude/projects/"+encode(cwd)+"/*.jsonl")):
            sid = os.path.basename(f)[:-6]
            if sid in used: continue
            ft = first_ts(f)
            if ft is None or st is None: continue
            d = abs(ft-st)
            if bd is None or d < bd: best, bd = sid, d
        if best and bd is not None and bd <= 900: out[pane] = best; used.add(best)
    for pane, cwd, args, st in cands:
        if pane in out: continue
        best = bm = None
        for f in glob.glob(os.path.expanduser("~/.claude/projects/"+encode(cwd)+"/*.jsonl")):
            sid = os.path.basename(f)[:-6]
            if sid in used: continue
            mt = os.path.getmtime(f)
            if st and mt < st: continue
            if bm is None or mt > bm: best, bm = sid, mt
        if best: out[pane] = best; used.add(best)
    return out

def patch(path, mapping):
    if not os.path.exists(path): return 0
    lines, n = [], 0
    for line in open(path):
        f = line.rstrip("\n").split("\t")
        if f and f[0] == "pane" and len(f) >= 11:
            key, full = f"{f[1]}:{f[2]}.{f[5]}", f[-1]
            if key in mapping and not re.search(r"[0-9a-f-]{36}", full):
                body = full[1:] if full.startswith(":") else full
                # rewrite claude panes, and panes resurrect logged as a bare shell
                # because claude sat deeper in the process tree
                if body.startswith("claude") or body in SHELLS or body == "":
                    f[-1] = f":claude --resume {mapping[key]}"; n += 1
            elif key in JOBMAP:
                body = full[1:] if full.startswith(":") else full
                if body in SHELLS or body == "":
                    f[-1] = ":" + JOBMAP[key]; n += 1
            line = "\t".join(f) + "\n"
        lines.append(line)
    open(path, "w").writelines(lines)
    return n

if __name__ == "__main__":
    mp = build_map()
    if len(sys.argv) > 1 and sys.argv[1] == "--patch":
        tgt = os.path.realpath(os.path.expanduser("~/.local/share/tmux/resurrect/last"))
        print(f"patched {patch(tgt, mp)} panes ({len(mp)} claude, {len(JOBMAP)} jobs) in {os.path.basename(tgt)}")
    else:
        for k in sorted(mp): print(f"{k}\t{mp[k]}")
