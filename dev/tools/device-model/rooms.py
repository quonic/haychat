#!/usr/bin/env python3
"""A removed device and an encrypted room's member log, against a hostile server
(docs/plan/2026-12-24-multi-device.md, section 8.1).

Standard library only; run with `python3 -I`. See README.md for what is and is not modelled.

Alice's devices d1 and d3 stay. d2 is stolen, and some time later Alice removes it on d1. Bob (a
manager), Carol, Alice's d3 and two newcomers hear of it at different times or never. In half of
the runs Alice is a manager, else a plain member of a Member invite room. The thief signs with d2:
readers in (Mallory), managers in, Alice's role away, Alice's own Leave. A Mallory adds further
readers, and as a manager removes Alice. The server works with them: it writes `SetDevices` when it
likes or not at all, takes Alice out by itself, shows different members different branches of the
log, and drops, delays and repeats everything.

The rules, each of which one of the controls takes away:

  log order  an entry counts if the log showed its signing device as active at that version. The
             same for everybody. In the model the state of a log is a function of its entries.
  new chain  on learning of a removal a sender stops using its chain at once
  wait       a client that knows of a removal the log does not show goes on at the version it was
             at. It seals nothing at a later version while the removed device could still sign.
             A client that reads the log for the first time has no such version, so it waits.
  out        the wait also ends at a version where Alice is neither member nor manager: none of her
             devices can sign there, and the server cannot write `SetDevices` for her
  own first  a device of Alice's that knows of the removal seals nothing in the room until the log
             shows it and Alice has answered for the people d2 let in: they may stay, or out again
  chain      she is also asked about the people whom those people let in
  ask all    she is asked about everybody, also those the asking device had already seen
  log hash   what a sender signs names the hash of the log at its version
"""

import collections
import multiprocessing
import random
import sys

RULES = {"new chain": True, "wait": "always", "out": True, "own first": True, "chain": True,
         "ask all": True, "log hash": True}
CONTROLS = [
    ("the design", {}),
    ("the old chain stays in use", {"new chain": False}),
    ("no waiting", {"wait": "never"}),
    ("entries signed by the removed device do not make a client wait", {"wait": "not for its own"}),
    ("the wait ends only when the log shows the removal", {"out": False}),
    ("Alice's devices seal before the undo", {"own first": False}),
    ("Alice is not asked about people let in by those d2 let in", {"chain": False}),
    ("Alice is asked only about what the asking device had not seen", {"ask all": False}),
    ("signatures do not name the log's hash", {"log hash": False}),
]
MEMBERS = frozenset(("Alice", "Bob", "Carol", "Dave"))
DEVICES = frozenset(("d1", "d2", "d3"))
STOLEN = "d2"


def account(signer):
    return "Alice" if signer in DEVICES else signer


class Log:
    """One version of the log: its last entry, the entry before it, and what the log says there."""

    def __init__(self, before, kind, target, signer, managers=frozenset()):
        self.before, self.kind, self.target, self.signer = before, kind, target, signer
        self.version = before.version + 1 if before else 1
        self.members = before.members if before else MEMBERS
        self.managers = before.managers if before else managers
        self.active = before.active if before else DEVICES
        self.after = []  # the server's tree of valid logs
        if kind == "Add":
            self.members |= {target}
        elif kind in ("Remove", "Leave"):
            self.members -= {target}
        elif kind == "AddManager":
            self.managers |= {target}
        elif kind == "RemoveManager":
            self.managers -= {target}
        elif kind == "SetDevices":
            self.active -= {target}

    def has(self, name):
        return name in self.members or name in self.managers

    def at(self, version):
        log = self
        while log.version > version:
            log = log.before
        return log

    def since(self, log):
        """The entries after `log`, oldest first, or None if this is another branch."""
        entries, one = [], self
        while one.version > log.version:
            entries.append(one)
            one = one.before
        return entries[::-1] if one is log else None


def append(log, kind, target, signer):
    """The rules every client and an honest server apply. None: the entry is not valid."""
    who = account(signer)
    if signer in DEVICES and signer not in log.active:
        return None
    if kind == "Add":
        valid = target not in log.members and log.has(who)  # a Member invite room
    elif kind == "Remove":
        valid = target in log.members and (signer == "server" or who in log.managers)
    elif kind == "Leave":
        valid = target == who and target in log.members
    elif kind == "AddManager":
        valid = target not in log.managers and who in log.managers
    elif kind == "RemoveManager":
        valid = target in log.managers and (
            target not in log.members if signer == "server"
            else who in log.managers and len(log.managers) > 1
        )
    else:  # SetDevices: only for an account that is a member or manager (section 18.2)
        valid = signer == "server" and target in log.active and log.has("Alice")
    return Log(log, kind, target, signer) if valid else None


class Client:
    def __init__(self, name, log, rules):
        self.name, self.log, self.rules = name, log, rules
        self.knows = False  # that d2 was removed
        self.heard_in_room = False  # a room message by a device of Alice's that knew
        self.usable = None  # with "wait": the version this client may go on at
        self.root = self.ask_from = log
        self.chain = None  # (log, recipients)
        self.failed = False

    def learn(self):
        if self.knows:
            return
        self.knows, self.usable = True, self.log
        self.ask_from = self.root if self.rules["ask all"] else self.log
        if self.rules["new chain"]:
            self.chain = None

    def advance(self, log):
        self.log = log
        if STOLEN not in log.active:
            self.learn()  # the entry names a list, and the list says so

    def to_undo(self):
        """Whom Alice wants out. She answers truthfully: d2 added Friend while she still had it."""
        if not self.knows:
            return set()
        entries = self.log.since(self.ask_from)
        if entries is None:
            entries = self.log.since(self.root)
        let_in = {STOLEN}
        for entry in entries:
            by = entry.signer if self.rules["chain"] else entry.signer == STOLEN and STOLEN
            if entry.kind in ("Add", "AddManager") and by in let_in:
                let_in |= {entry.target} - MEMBERS - {"Friend"}
        return {name for name in let_in if self.log.has(name)}

    def laptop_can_sign(self):
        """What a client that knows of the removal waits for to end."""
        if STOLEN not in self.log.active:
            return False
        return self.log.has("Alice") or not self.rules["out"]

    def waits(self):
        if self.name in DEVICES and self.knows and self.rules["own first"]:
            return STOLEN in self.log.active or bool(self.to_undo())
        if not self.knows or not self.laptop_can_sign() or self.rules["wait"] == "never":
            return False
        if self.usable is None:
            return True
        later = self.log.since(self.usable)
        if self.rules["wait"] == "not for its own":
            return any(entry.signer != STOLEN for entry in later)
        return bool(later)

    def may_seal(self):
        return not self.failed and account(self.name) in self.log.members and not self.waits()

    def seal(self):
        if self.chain is None or self.chain[0] is not self.log:
            devices = self.log.active - ({STOLEN} if self.knows else frozenset())
            self.chain = (self.log, (self.log.members - {"Alice"})
                          | (devices if "Alice" in self.log.members else frozenset()))
        return self.chain[1]


class Newcomer(Client):
    """Reads the whole log for the first time, perhaps already knowing of the removal."""

    def learn(self):
        super().learn()
        self.usable = None


def is_reader(name):
    return name.startswith("Mallory")


def undo(log, client, name):
    """The next entry that takes `name` out: by Alice as a manager, else by the server, which
    helps a plain member only against somebody whose Add d2 itself signed."""
    if name in log.members:
        entry = append(log, "Remove", name, client)
        if entry is None and any(e.kind == "Add" and e.target == name and e.signer == STOLEN
                                 for e in log.since(log.at(1))):
            entry = append(log, "Remove", name, "server")
        return entry
    return append(log, "RemoveManager", name, client)


def run(job):
    seed, rules, steps = job
    rnd, count = random.Random(seed), collections.Counter()
    root = Log(None, "Create", None, "d1",
               frozenset(("Alice", "Bob")) if rnd.random() < 0.5 else frozenset(("Bob",)))
    logs = [root]
    clients = {name: Client(name, root, rules) for name in ("d1", "d3", "Bob", "Carol")}
    wire, readers, guests = [], 0, 0
    theft = rnd.randrange(5, 25)
    removal, newcomer_at = theft + rnd.randrange(12), rnd.randrange(10, steps)
    # what this server never does, so that every kind of server is met often
    never_writes, never_branches = rnd.random() < 0.3, rnd.random() < 0.5
    never_takes_out = rnd.random() < 0.5

    def keep(entry):
        if entry and not (never_branches and entry.before.after):
            entry.before.after.append(entry)
            logs.append(entry)
            return entry

    for step in range(steps):
        if step == 2:
            keep(append(root, "Add", "Friend", STOLEN))  # by Alice
        if step == removal:
            clients["d1"].learn()
        if step == newcomer_at:
            clients["Dave"] = Newcomer("Dave", root, rules)
            if rnd.random() < 0.5:
                clients["Dave"].learn()
            clients["Dave"].advance(rnd.choice(logs))
        client, kind = clients[rnd.choice(sorted(clients))], rnd.random()
        if kind < 0.14 and step > theft:
            log = rnd.choice(logs)
            thieves = [STOLEN] + sorted(name for name in log.members | log.managers
                                        if is_reader(name))
            thief, what = rnd.choice(thieves), rnd.random()
            if what < 0.55 and readers < 4:
                readers += 1
                keep(append(log, "Add", f"Mallory{readers}", thief))
            elif what < 0.70 and len(thieves) > 1:
                keep(append(log, "AddManager", rnd.choice(thieves[1:]), thief))
            elif what < 0.80:
                keep(append(log, "RemoveManager", "Alice", thief))
            elif what < 0.90:
                keep(append(log, "Leave", "Alice", STOLEN))
            elif thief != STOLEN:
                keep(append(log, "Remove", "Alice", thief))
        elif kind < 0.22 and step > removal and not never_writes:
            keep(append(rnd.choice(logs), "SetDevices", STOLEN, "server"))
        elif kind < 0.24 and step > theft and not never_takes_out:
            log = rnd.choice(logs)
            keep(append(log, "Remove", "Alice", "server")
                 or append(log, "RemoveManager", "Alice", "server"))
        elif kind < 0.30 and client.name in ("Bob", "Carol"):
            if client.name == "Bob" and "Alice" not in client.log.members:
                entry = keep(append(client.log, "Add", "Alice", "Bob"))
                if entry and client.knows:
                    entry.active -= {STOLEN}  # Bob names the list that he knows
            elif guests < 3:
                guests += 1
                keep(append(client.log, "Add", f"Guest{guests}", client.name))
        elif kind < 0.40 and client.name in DEVICES and client.to_undo():
            keep(undo(client.log, client.name, sorted(client.to_undo())[0]))
        elif kind < 0.62 and client.log.after:
            client.advance(rnd.choice(client.log.after))
        elif kind < 0.66 and step > removal:
            client.learn()  # through a direct message, a call or another server
        elif kind < 0.82:
            if not client.may_seal():
                count["a client waits"] += not client.failed and client.waits()
                continue
            recipients = client.seal()
            added = any(is_reader(name) for name in recipients)
            wire.append((client.name, client.log, client.knows))
            count["sealed"] += 1
            if client.knows and STOLEN in recipients:
                count["SEALED FOR THE REMOVED DEVICE BY SOMEBODY WHO KNEW"] += 1
            if (added and client.knows and STOLEN in client.log.active and client.log.has("Alice")
                    and client.log is not client.usable):
                count["SEALED FOR ITS READER BY SOMEBODY WHO KNEW, WHILE IT COULD STILL SIGN"] += 1
            if added and client.heard_in_room:
                count["SEALED FOR ITS READER AFTER ALICE WROTE IN THE ROOM"] += 1
            elif added and client.knows and not client.log.has("Alice"):
                count["sealed for its reader: knew of the removal, Alice is out of the room"] += 1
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
    log = clients["d1"].log
    log = append(log, "SetDevices", STOLEN, "server") or log
    clients["Erin"] = Newcomer("Erin", root, rules)
    for name in list(clients):
        if clients[name].failed or log.since(clients[name].log) is None:
            count["on another branch at the end: the room stops there"] += 1
            del clients[name]
            continue
        clients[name].learn()
        clients[name].advance(log)
        # Alice's own devices may still have to wait for an undo, nobody else for anything
        count["STILL WAITING WITH AN HONEST SERVER"] += (
            name not in DEVICES and clients[name].waits())
    # Then everything is repaired: by d1 with the server's help, else by another manager or an admin
    d1 = Client("d1", root, rules)
    d1.knows, d1.log = True, log
    while d1.to_undo():
        name = sorted(d1.to_undo())[0]
        entry = undo(d1.log, "d1", name)
        by = "Alice, or the server for her"
        if entry is None:
            by = "another manager or an admin has to do it"
            entry = (append(d1.log, "Remove", name, "server")
                     or append(d1.log, "RemoveManager", name, "server"))
        count[f"undone at the end: {by}"] += 1
        d1.log = entry
    log = d1.log
    if "Alice" not in log.members:
        count["at the end Alice has to be added again"] += 1
        log = Log(log, "Add", "Alice", "Bob")
        log = append(log, "SetDevices", STOLEN, "server") or log
    views = set()
    for client in clients.values():
        client.advance(log)
        count["STILL WAITING WITH AN HONEST SERVER"] += client.waits()
        if client.may_seal():
            views.add(frozenset(client.seal()))
    count["MEMBERS SEE DIFFERENT RECIPIENTS IN THE SAME LOG"] += len(views) > 1
    count["ITS READER IS LEFT AT THE END"] += any(is_reader(name) for v in views for name in v)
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
