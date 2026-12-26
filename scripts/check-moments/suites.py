#!/usr/bin/env python3
"""The app's tests, every suite in a program of its own. One that ends its program, such as a picture that needs a graphics
chip where there is none, takes no other along, and it is found by its name.

  suites.py OUT [--only REGEX] [--each] [--jobs N]

OUT gets a log for each suite. --only: a part of the names. --each: a program for each test. The app has to be built.
It ends with 0 when no test stays red alone and nothing died for another reason than a missing graphics chip."""
import argparse, collections, concurrent.futures, os, pathlib, re, subprocess, sys, time

ask = argparse.ArgumentParser()
ask.add_argument("out"); ask.add_argument("--only", default=""); ask.add_argument("--each", action="store_true"); ask.add_argument("--jobs", type=int, default=os.cpu_count() or 4)
ask = ask.parse_args()
OUT = pathlib.Path(ask.out); OUT.mkdir(parents=True, exist_ok=True)
RUN = os.environ.get("TEST_SH", "app/scripts/test.sh")
NO_CHIP = "Target device architecture is nil"
began = time.time()
since = lambda: f"{time.time() - began:.0f} s"


def names():
    said = subprocess.run([RUN, "list", "--skip-build"], capture_output=True, text=True)
    all = [line.strip() for line in said.stdout.splitlines() if re.fullmatch(r"\w+\.[^\s]+", line.strip())]
    if not all:
        sys.exit(f"no tests found: {said.stdout[-800:]} {said.stderr[-1500:]}")
    return [name for name in all if re.search(ask.only, name)]


def short(name):
    """XdiveAppTests.AIListTests/whoGoes() -> whoGoes"""
    return re.split(r"[./]", name.split("(")[0])[-1]


def run(what, tests, more=()):
    """One program for these tests: its words, and how it went for each."""
    is_new = "(" in tests[0]
    pattern = "^(" + "|".join(re.escape(name) for name in tests) + ")" + ("" if is_new else "$")
    log = OUT / (re.sub(r"\W+", "-", what)[:120] + ".txt")
    how = [RUN, "--skip-build", "--ignore-lock", "--disable-xctest" if is_new else "--disable-swift-testing", *more, "--filter", pattern]
    with open(log, "w") as to:
        code = subprocess.run(how, stdout=to, stderr=subprocess.STDOUT, env={**os.environ, "STUCK_AFTER": "240"}).returncode
    text = log.read_text(errors="replace")
    # A test with a title of its own is named by that, so the last line has to speak for it: all of these ran, and well.
    ran = re.search(r"(✔|✘) Test run with (\d+) test", text) if is_new else re.search(r"Executed (\d+) tests?, with (\d+) failure", text)
    many, well = (0, False) if not ran else (int(ran[2]), ran[1] == "✔") if is_new else (int(ran[1]), ran[2] == "0")
    all_ran, went = many >= len(tests), {}
    for name in tests:
        its = re.escape(short(name))
        if is_new:
            red, green = re.search(rf"✘ Test {its}\(.*failed after", text), re.search(rf"✔ Test {its}\(.*passed after", text)
        else:
            red, green = re.search(rf"-\[\S+ {its}\]' failed", text), re.search(rf"-\[\S+ {its}\]' passed", text)
        went[name] = "red" if red else "green" if green or (all_ran and well) else "red" if all_ran and len(tests) == 1 else "died"
    return went, text


def side_by_side(jobs):
    with concurrent.futures.ThreadPoolExecutor(ask.jobs) as pool:
        return list(pool.map(lambda job: (job, run(*job)), jobs))


all = names()
groups = collections.OrderedDict()
for name in all:
    module, rest = name.split(".", 1)
    groups.setdefault(name if ask.each else f"{module}.{rest.split('/')[0]}" if "/" in rest else f"{module} alone", []).append(name)
print(f"{len(all)} tests in {len(groups)} programs, {ask.jobs} at once", flush=True)
went, whole = {}, {}
for (what, tests, *_), (its, text) in side_by_side(list(groups.items())):
    went.update(its)
    whole.update({name: text for name in tests})
print(f"first go: {collections.Counter(went.values())}, {since()}", flush=True)

# A suite that died says nothing about those that hadn't come yet: each of them alone. Red beside others is not red yet.
again = [name for name, how in went.items() if how == "died" or (how == "red" and not ask.each)]
first = dict(went)
if again and not ask.each:
    for (what, tests, *_), (its, text) in side_by_side([(f"alone {name}", [name], ("--no-parallel",)) for name in again]):
        went.update(its)
        whole[tests[0]] = text
no_chip = [name for name, how in went.items() if how == "died" and NO_CHIP in whole[name]]
died = [name for name, how in went.items() if how == "died" and name not in no_chip]
red = [name for name, how in went.items() if how == "red"]
beside = [name for name in again if first[name] == "red" and went[name] == "green"]
print(f"{sum(how == 'green' for how in went.values())} of {len(all)} green, {since()}")
for title, some in [("red beside others, green alone", beside), ("not here, they draw with a graphics chip", no_chip), ("DIED", died), ("RED", red)]:
    if some:
        print(f"{title} ({len(some)}): " + ", ".join(sorted(some)))
for name in red + died:
    lines = [line for line in whole[name].splitlines() if re.search(r"recorded an issue|failed after|error: -|Fatal error|signal|failed assertion|stand still", line)]
    print(f"--- {name}\n" + "\n".join(line[:600] for line in lines[:12]))
measured = sorted({line for text in whole.values() for line in text.splitlines() if line.startswith("MEASURED")})
print("\n".join(line[:300] for line in measured[:60]))
sys.exit(1 if red or died else 0)
