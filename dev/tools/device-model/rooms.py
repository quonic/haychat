#!/usr/bin/env python3
"""A removed device and an encrypted room's member log, against a hostile server
(docs/plan/2026-12-24-multi-device.md, section 8.1).

Standard library only; run with `python3 -I`. See README.md for what is and is not modelled.

Alice's devices d1 and d3 stay. d2 is stolen, and some time later Alice removes it on d1. Bob,
Carol, Alice's d3 and a newcomer hear of it at different times or never. The server works with the
thief: it lets d2 sign entries that add readers, writes `SetDevices` when it likes or not at all,
shows different members different branches of the log, and drops, delays and repeats everything.

The rules, each of which one of the controls takes away:

  log order  an entry counts if the log showed its signing device as active at that version. The
             same for everybody. In the model the state of a log is a function of its entries.
  new chain  on learning of a removal a sender stops using its chain at once
  wait       a client that knows of a removal the log does not show goes on at the version it was
             at. It seals nothing at a later version until the log shows the removal. A client
             that reads the log for the first time has no such version, so it waits.
  own first  a device of Alice's that knows of the removal seals nothing in the room until the log
             shows it and Alice has answered for the people d2 added: "that was me", or out again.
             d1 asks about those it had not seen or had first seen shortly before the removal
  ask all    another device of Alice's does not know what d1 had seen. It asks about everybody d2
             ever added, unless a note from d1 tells it
  log hash   what a sender signs names the hash of the log at its version
"""

import collections
import multiprocessing
import random
import sys

RULES = {"new chain": True, "wait": "always", "own first": True, "ask all": True,
         "log hash": True}
CONTROLS = [
    ("the design", {}),
    ("the old chain stays in use", {"new chain": False}),
    ("no waiting", {"wait": "never"}),
    ("entries signed by the removed device do not make a client wait", {"wait": "not for its own"}),
    ("Alice's devices seal before the undo", {"own first": False}),
    ("Alice's other device asks only about what it had not seen", {"ask all": False}),
    ("signatures do not name the log's hash", {"log hash": False}),
]
MEMBERS = frozenset(("Alice", "Bob", "Carol", "Dave"))
DEVICES = frozenset(("d1", "d2", "d3"))
STOLEN = "d2"
WINDOW = 12  # d1 asks about everything d2 signed this many steps before the removal ("30 days")


class Log:
    """One version of the log: its last entry, the entry before it, and what the log says there."""

    ids = 0

    def __init__(self, before, kind, target, signer):
        Log.ids += 1
        self.id, self.before = Log.ids, before
        self.kind, self.target, self.signer = kind, target, signer
        self.version = before.version + 1 if before else 1
        self.members = before.members if before else MEMBERS
        self.active = before.active if before else DEVICES
        self.added_by_stolen = before.added_by_stolen if before else frozenset()
        if kind == "Add":
            self.members |= {target}
            if signer == STOLEN:
                self.added_by_stolen |= {target}
        elif kind == "Remove":
            self.members -= {target}
        elif kind == "SetDevices":
            self.active -= {target}

    def at(self, version):
        log = self
        while log.version > version:
            log = log.before
        return log

    def since(self, log):
        """The entries after `log`, or None if this is another branch."""
        entries, one = [], self
        while one.version > log.version:
            entries.append(one)
            one = one.before
        return entries if one is log else None


def append(log, kind, target, signer):
    """The rules every client and an honest server apply. None: the entry is not valid."""
    if signer in DEVICES and signer not in log.active:
        return None
    if (kind == "Add") == (target in log.members) and kind != "SetDevices":
        return None
    if kind == "SetDevices" and target not in log.active:
        return None
    return Log(log, kind, target, signer)


class Client:
    def __init__(self, name, log, rules):
        self.name, self.log, self.rules = name, log, rules
        self.knows = False  # that d2 was removed
        self.heard_in_room = False  # a room message by a device of Alice's that knew
        self.usable = None  # with "wait": the version this client may go on at
        self.root = log
        self.trusted = None  # Alice's devices: she need not be asked about anything up to here
        self.chain = None  # (log, recipients)
        self.failed = False

    def learn(self, trusted=None):
        if self.knows:
            return
        self.knows, self.usable = True, self.log
        self.trusted = trusted or (self.root if self.rules["ask all"] else self.log)
        if self.rules["new chain"]:
            self.chain = None

    def advance(self, log):
        self.log = log
        if STOLEN not in log.active:
            self.learn()  # the entry names a list, and the list says so

    def asks_about(self):
        """Members whom d2 added and for whom Alice has to answer on this device."""
        if not self.knows:
            return set()
        entries = self.log.since(self.trusted)
        if entries is None:  # the note is about another branch
            entries = self.log.since(self.root)
        return {e.target for e in entries if e.signer == STOLEN} & self.log.members

    def to_undo(self):
        """Alice answers truthfully: d2 added Friend while she still had it."""
        return self.asks_about() - {"Friend"}

    def may_seal(self):
        if self.failed:
            return False
        if self.name in DEVICES and self.knows and self.rules["own first"]:
            return STOLEN not in self.log.active and not self.to_undo()
        if not self.knows or STOLEN not in self.log.active or self.rules["wait"] == "never":
            return True
        if self.usable is None:
            return False
        later = self.log.since(self.usable)
        if self.rules["wait"] == "not for its own":
            return all(entry.signer == STOLEN for entry in later)
        return not later

    def seal(self):
        if self.chain is None or self.chain[0] is not self.log:
            devices = self.log.active - ({STOLEN} if self.knows else frozenset())
            self.chain = (self.log, (self.log.members - {"Alice"}) | devices)
        return self.chain[1]


class Newcomer(Client):
    """Reads the whole log for the first time, perhaps already knowing of the removal."""

    def learn(self, trusted=None):
        super().learn(trusted)
        self.usable = None


def run(job):
    seed, rules, steps = job
    rnd, count = random.Random(seed), collections.Counter()
    root = Log(None, "Create", None, "d1")
    after = {root.id: []}  # the server's tree of valid logs
    logs = [root]
    clients = {name: Client(name, root, rules) for name in ("d1", "d3", "Bob", "Carol")}
    wire, readers, guests = [], 0, 0
    theft = rnd.randrange(5, 25)
    removal, newcomer_at = theft + rnd.randrange(WINDOW), rnd.randrange(10, steps)
    seen_by_d1 = []  # its log at every step until the removal
    # what this server never does, so that every kind of server is met often
    never_writes, never_branches = rnd.random() < 0.3, rnd.random() < 0.5

    def grow(log, kind, target, signer):
        if never_branches and after[log.id]:
            return
        entry = append(log, kind, target, signer)
        if entry:
            after[log.id].append(entry)
            after[entry.id] = []
            logs.append(entry)

    for step in range(steps):
        if step == 2:
            grow(root, "Add", "Friend", STOLEN)  # by Alice
        if step == removal:
            clients["d1"].learn(seen_by_d1[max(0, step - WINDOW)])
            count["d1 asks Alice about Friend"] += "Friend" in clients["d1"].asks_about()
        elif step < removal:
            seen_by_d1.append(clients["d1"].log)
        if step == newcomer_at:
            clients["Dave"] = Newcomer("Dave", rnd.choice(logs), rules)
            if rnd.random() < 0.5:
                clients["Dave"].learn()
            clients["Dave"].advance(clients["Dave"].log)
        client, kind = clients[rnd.choice(sorted(clients))], rnd.random()
        if kind < 0.10 and step > theft and readers < 3:
            readers += 1
            grow(rnd.choice(logs), "Add", f"Mallory{readers}", STOLEN)
        elif kind < 0.20 and step > removal and not never_writes:
            grow(rnd.choice(logs), "SetDevices", STOLEN, "server")
        elif kind < 0.26 and client.name in ("Bob", "Carol") and guests < 3:
            guests += 1
            grow(client.log, "Add", f"Guest{guests}", client.name)
        elif kind < 0.38 and client.name in DEVICES and client.to_undo():
            grow(client.log, "Remove", sorted(client.to_undo())[0], client.name)
        elif kind < 0.60 and after[client.log.id]:
            client.advance(rnd.choice(after[client.log.id]))
        elif kind < 0.64 and step > removal:
            if client.name == "d3" and rnd.random() < 0.5:
                client.trusted = clients["d1"].trusted  # the note
                client.learn(clients["d1"].trusted)
            client.learn()  # through a direct message, a call or another server
        elif kind < 0.80:
            if not client.may_seal():
                count["a client waits"] += not client.failed
                continue
            recipients = client.seal()
            added = {name for name in recipients if name.startswith("Mallory")}
            wire.append((client.name, client.log, client.knows))
            count["sealed"] += 1
            if client.knows and STOLEN in recipients:
                count["SEALED FOR THE REMOVED DEVICE BY SOMEBODY WHO KNEW"] += 1
            if added and client.knows and STOLEN in client.log.active:
                count["SEALED FOR ITS READER BY SOMEBODY WHO KNEW, BEFORE SETDEVICES"] += (
                    client.log is not client.usable
                )
            if added and client.heard_in_room:
                count["SEALED FOR ITS READER AFTER ALICE WROTE IN THE ROOM"] += 1
            elif added and client.knows:
                count["sealed for its reader: knew of the removal, no undo yet"] += 1
            elif added:
                count["sealed for its reader: had not heard of the removal"] += 1
        elif wire:
            sender, log, knew = rnd.choice(wire)
            if sender == client.name or client.failed or client.log.version < log.version:
                continue
            if rules["log hash"] and client.log.at(log.version) is not log:
                client.failed = True
                count["a client notices two branches of the log"] += 1
            elif knew and sender in DEVICES:
                client.learn()
                client.heard_in_room = True

    # The server turns honest on the branch that d1 follows: everybody gets the list and the log.
    main = clients["d1"].log
    if STOLEN in main.active:
        main = append(main, "SetDevices", STOLEN, "server")
    for target in sorted(main.members):
        if target.startswith("Mallory") and target in main.added_by_stolen:
            main = append(main, "Remove", target, "d1")
    clients["Erin"] = Newcomer("Erin", root, rules)
    views = set()
    for client in clients.values():
        if client.failed or main.since(client.log) is None:
            count["on another branch at the end: the room stops there"] += 1
            continue
        client.learn()
        client.advance(main)
        if not client.may_seal():
            count["STILL WAITING WITH AN HONEST SERVER"] += 1
            continue
        views.add(frozenset(client.seal()))
    count["MEMBERS SEE DIFFERENT RECIPIENTS IN THE SAME LOG"] += len(views) > 1
    count["ITS READER IS LEFT AT THE END"] += any("Mallory" in name for v in views for name in v)
    return count


def main():
    runs = int(sys.argv[1]) if len(sys.argv) > 1 else 4000
    steps = int(sys.argv[2]) if len(sys.argv) > 2 else 120
    broken = False
    with multiprocessing.Pool() as pool:
        for name, change in CONTROLS:
            rules = dict(RULES, **change)
            total = collections.Counter()
            jobs = ((seed, rules, steps) for seed in range(runs))
            for count in pool.imap_unordered(run, jobs, chunksize=50):
                total.update(count)
            print(f"== {name}")
            for key in sorted(key for key in total if total[key]):
                print(f"   {total[key]:>9}  {key}")
            failures = sum(total[key] for key in total if key.isupper())
            # the design must have no failure, and every control must show one
            if bool(failures) == (not change):
                broken = True
                print("   UNEXPECTED")
    sys.exit(1 if broken else 0)


if __name__ == "__main__":
    main()
