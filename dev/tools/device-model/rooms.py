#!/usr/bin/env python3
"""A removed device and an encrypted room's member log, against a hostile server
(docs/plan/2026-12-24-multi-device.md, section 8.1).

Standard library only; run with `python3 -I`. See README.md for what is and is not modelled.

Alice's devices d1 and d3 stay. d2 is stolen, and some time later Alice removes it on d1. Bob (a
manager), Carol, Alice's d3 and two newcomers hear of it at different times or never. In half of
the runs Alice is a manager, else a plain member of a Member invite room. The thief signs with d2:
readers in (Mallory), managers in, Alice's role away, Alice's own Leave, and dates it years back. A
Mallory adds further readers, and as a manager removes Alice. The server works with them: it writes
`SetDevices` when it likes or not at all, takes Alice out by itself, shows different members
different branches of the log, and drops, delays and repeats everything.

Bob and Carol know nothing. They take the readers out, let them in again, and Bob makes some of them
managers, all in good faith. So who may be there is no matter of names: `Log.legit` says who would be
in the room if the thief had never signed anything. Whoever is there beyond that is a reader.
Somebody else with a session of Alice's asks the server for its help against anybody.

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
  roles      and about the role that somebody gave, in good faith, to a person let in that way
  left       also when that person had left before, or d2 or the server had taken them out
  right      what somebody did counts by the right they used: as a manager by d2 it is doubtful, also
             if they are a member by Bob's word
  last       only the last entry about somebody decides. Whom Bob let in again is no longer d2's guest
  ask all    she is asked about everybody, also those the asking device had already seen
  log hash   what a sender signs names the hash of the log at its version

The server takes somebody out for Alice when she is no manager. It goes by:

  newest     their newest Add, which d2 must have signed
  members    nobody who is a manager
  clock      when the server itself received that Add, not the date in it
  day        since the day that Alice names
  90 days    and at most 90 days before the removal
"""

import collections
import multiprocessing
import random
import sys

RULES = {"new chain": True, "wait": "always", "out": True, "own first": True, "chain": True,
         "ask all": True, "log hash": True, "roles": True, "left": True, "right": True, "last": True,
         "newest": True, "members": True, "clock": True, "day": True, "90 days": True}
CONTROLS = [
    ("the design", {}),
    ("the old chain stays in use", {"new chain": False}),
    ("no waiting", {"wait": "never"}),
    ("entries signed by the removed device do not make a client wait", {"wait": "not for its own"}),
    ("the wait ends only when the log shows the removal", {"out": False}),
    ("Alice's devices seal before the undo", {"own first": False}),
    ("Alice is not asked about people let in by those d2 let in", {"chain": False}),
    ("Alice is asked only about what the asking device had not seen", {"ask all": False}),
    ("Alice is not asked about a role that her guest got in good faith", {"roles": False}),
    ("whom d2 let in and who left is no guest any more", {"left": False}),
    ("a manager by d2 counts only as a member", {"right": False}),
    ("whom d2 let in once stays its guest", {"last": False}),
    ("the server helps against any Add by d2", {"newest": False}),
    ("the server helps against managers", {"members": False}),
    ("the server goes by the dates in the entries", {"clock": False}),
    ("the server helps from before the day", {"day": False}),
    ("the server helps from any day on", {"90 days": False}),
    ("signatures do not name the log's hash", {"log hash": False}),
]
MEMBERS = frozenset(("Alice", "Bob", "Carol", "Dave"))
DEVICES = frozenset(("d1", "d2", "d3"))
STOLEN = "d2"
HONEST = frozenset(("d1", "d3", "Bob", "Carol"))
START, HELP_DAYS = 20_000, 90  # days


class World:
    """What only the server and the test know. Times are in days."""

    def __init__(self):
        self.now, self.stolen, self.stolen_at, self.removed_at = START, False, 0, None


def account(signer):
    return "Alice" if signer in DEVICES else signer


class Log:
    """One version of the log: its last entry, the entry before it, and what the log says there."""

    def __init__(self, before, kind, target, signer, managers=frozenset(), dated=None):
        self.before, self.kind, self.target, self.signer = before, kind, target, signer
        self.version = before.version + 1 if before else 1
        self.members = before.members if before else MEMBERS
        self.managers = before.managers if before else managers
        self.active = before.active if before else DEVICES
        self.after = []  # the server's tree of valid logs
        self.world = before.world if before else World()
        self.received = self.world.now
        self.dated = self.received if dated is None else dated
        self.legit = before.legit if before else (self.members, self.managers)
        if before and not (self.world.stolen and signer == STOLEN):
            self.legit = self.without_the_thief()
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

    def without_the_thief(self):
        """Who would be in the room, and a manager: what the signer could not do in a log without the
        thief's entries has no effect. Nobody makes somebody a manager in good faith who is in the
        room only because of the thief, or was, until they left."""
        members, managers = self.before.legit
        by, target = account(self.signer), self.target
        manager = by == "server" or by in managers
        if self.kind == "Add" and (by in members or by in managers):
            members |= {target}
        elif self.kind == "Leave" or self.kind == "Remove" and manager:
            members -= {target}
        elif self.kind == "AddManager" and manager:
            if target in members or (target not in self.before.members
                                     and not self.before.left_as_guest(target)):
                managers |= {target}
        elif self.kind == "RemoveManager" and manager:
            managers -= {target}
        return members, managers

    def left_as_guest(self, name):
        """Whether `name` is out of the room, was in it only because of the thief, and nobody honest
        took them out: they left, or d2 or the server did it, or a manager by the thief."""
        log = self
        while log.before:
            if log.target == name and log.kind in ("Add", "Remove", "Leave"):
                members, managers = log.before.legit
                honest = log.signer not in (STOLEN, "server") and account(log.signer) in managers
                return (log.kind != "Add" and name not in members
                        and (log.kind == "Leave" or not honest))
            log = log.before
        return False

    def readers(self, names):
        """Those of names who read here only because of the thief."""
        return {name for name in names if is_reader(name) and name not in self.legit[0]}

    def newest_add(self, name, signers=None):
        log = self
        while log:
            if log.kind == "Add" and log.target == name and (not signers or log.signer in signers):
                return log
            log = log.before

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


def append(log, kind, target, signer, dated=None):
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
    return Log(log, kind, target, signer, dated=dated) if valid else None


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

    def doubts(self):
        """Whom Alice wants out, and whose role she wants away, as client/room_lost.odin asks for
        them. She answers truthfully: d2 added Friend while she still had it."""
        let_in, made, guests = set(), set(), set()
        if not self.knows:
            return let_in, made
        rules = self.rules
        entries = self.log.since(self.ask_from)
        if entries is None:
            entries = self.log.since(self.root)
        for entry in entries:
            doubtful = entry.signer == STOLEN
            if is_reader(entry.signer) and rules["chain"]:
                as_manager = entry.signer in entry.before.managers and rules["right"]
                doubtful = entry.signer in (made if as_manager else let_in)
            target = entry.target
            if not is_reader(target):
                continue
            if entry.kind in ("Add", "Remove", "Leave") and rules["last"]:
                let_in.discard(target)
            if entry.kind == "Add":
                guests.discard(target)
                if doubtful:
                    let_in.add(target)
                    guests.add(target)
            if entry.kind in ("Remove", "Leave"):
                honest = entry.kind == "Remove" and not doubtful and entry.signer != "server"
                if honest or not rules["left"]:
                    guests.discard(target)
            if entry.kind in ("AddManager", "RemoveManager"):
                made.discard(target)
            if entry.kind == "AddManager" and (doubtful or target in guests and rules["roles"]):
                made.add(target)
        return let_in & self.log.members, made

    def to_undo(self):
        return set.union(*self.doubts())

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
    return bool(name) and name.startswith("Mallory")


def server_helps(log, name, since, rules):
    """Whether the server takes `name` out for Alice (server/database_lost_device.odin)."""
    removed_at = log.world.removed_at
    if removed_at is None or "Alice" not in log.members or "Alice" in log.managers:
        return False  # as a manager she signs it herself
    if name not in log.members or name in log.managers and rules["members"]:
        return False
    newest = log.newest_add(name, None if rules["newest"] else (STOLEN,))
    if newest is None or newest.signer != STOLEN:
        return False
    first = max(since if rules["day"] else 0, removed_at - HELP_DAYS if rules["90 days"] else 0)
    return (newest.received if rules["clock"] else newest.dated) >= first


def took_out(log, name, count):
    newest = log.newest_add(name)
    count["TOOK OUT SOMEBODY WHOM AN HONEST MEMBER HAD LET IN"] += (
        newest is None or newest.signer in HONEST)


def server_help(log, name, since, rules, count):
    """The server's entry if it helps, and what it must never do."""
    if not server_helps(log, name, since, rules):
        count["the server refuses to help"] += 1
        return None
    count["the server helps"] += 1
    took_out(log, name, count)
    newest, first = log.newest_add(name), max(since, log.world.removed_at - HELP_DAYS)
    count["THE SERVER HELPED AGAINST A MANAGER"] += name in log.managers
    count["THE SERVER HELPED FROM BEFORE THE DAY OR THE 90 DAYS"] += (
        newest is not None and newest.received < first)
    return append(log, "Remove", name, "server")


def undo(client, rules, count):
    """The next step of what Alice wants undone (client/room_undo.odin): as a manager she signs it,
    first the role and then the Remove. Else the server helps, but not against a manager."""
    log, (let_in, made) = client.log, client.doubts()
    if "Alice" not in log.managers:
        guests = sorted(let_in - made)
        return server_help(log, guests[0], log.world.stolen_at, rules, count) if guests else None
    if made:
        return append(log, "RemoveManager", min(made), client.name)
    entry = append(log, "Remove", min(let_in), client.name)
    if entry:
        took_out(log, min(let_in), count)
    return entry


def good_faith(rnd, client, readers):
    """What Bob and Carol do who have not heard of anything, or do not care. None: a new guest."""
    log, what = client.log, rnd.random()
    names = [f"Mallory{number + 1}" for number in range(readers)]
    there = [name for name in names if name in log.members]
    away = [name for name in names if name not in log.members]
    if away and client.name == "Bob" and what < 0.08:
        return "AddManager", rnd.choice(away)
    if there and client.name == "Bob" and what < 0.35:
        return "AddManager", rnd.choice(there)
    if there and client.name == "Bob" and what < 0.60:
        # Rather one who got a role, and he forgets about that.
        return "Remove", rnd.choice([name for name in there if name in log.managers] or there)
    if away and what < 0.80:
        return "Add", rnd.choice(away)
    return None


def run(job):
    seed, rules, steps = job
    rnd, count = random.Random(seed), collections.Counter()
    root = Log(None, "Create", None, "d1",
               frozenset(("Alice", "Bob")) if rnd.random() < 0.5 else frozenset(("Bob",)))
    logs, world = [root], root.world
    clients = {name: Client(name, root, rules) for name in ("d1", "d3", "Bob", "Carol")}
    wire, readers, guests = [], 0, 0
    theft = rnd.randrange(5, 25)
    removal, newcomer_at = theft + rnd.randrange(12), rnd.randrange(10, steps)
    # what this server never does, so that every kind of server is met often
    never_writes, never_branches = rnd.random() < 0.3, rnd.random() < 0.5
    never_takes_out = rnd.random() < 0.5
    # From the theft to the removal it is never more than 90 days. From Friend's Add it can be.
    days = rnd.choice((1, 6))
    world.stolen_at = START + theft * days

    def keep(entry):
        if entry and not (never_branches and entry.before.after):
            entry.before.after.append(entry)
            logs.append(entry)
            return entry

    for step in range(steps):
        world.now, world.stolen = START + step * days, step > theft
        if step == 2:
            keep(append(root, "Add", "Friend", STOLEN))  # by Alice
        if step == removal:
            world.removed_at = world.now
            clients["d1"].learn()
        if step == newcomer_at:
            clients["Dave"] = Newcomer("Dave", root, rules)
            if rnd.random() < 0.5:
                clients["Dave"].learn()
            clients["Dave"].advance(rnd.choice(logs))
        client, kind = clients[rnd.choice(sorted(clients))], rnd.random()
        # Often the newest, so that things also follow on each other.
        log = logs[-1] if rnd.random() < 0.5 else rnd.choice(logs)
        if kind < 0.14 and step > theft:
            # Often where Bob took out one with a role, who lets somebody in again.
            managers_away = []
            if rnd.random() < 0.5:
                for one in logs[:-21:-1]:
                    managers_away = sorted(filter(is_reader, one.managers - one.members))
                    if managers_away:
                        log = one
                        break
            thieves = [STOLEN] + sorted(name for name in log.members | log.managers
                                        if is_reader(name))
            thief, what = rnd.choice(thieves), rnd.random()
            dated = rnd.choice((0, None)) if thief == STOLEN else None
            names = [f"Mallory{number + 1}" for number in range(readers)]
            away = [name for name in names if name not in log.members]
            if managers_away:
                thief, what, dated = rnd.choice(managers_away), what * 0.55, None
            if what < 0.40 and readers < 4:
                readers += 1
                keep(append(log, "Add", f"Mallory{readers}", thief, dated))
            elif what < 0.55 and away:
                keep(append(log, "Add", rnd.choice(away), thief, dated))  # also herself
            elif what < 0.70 and len(thieves) > 1:
                keep(append(log, "AddManager", rnd.choice(thieves[1:]), thief, dated))
            elif what < 0.76:
                keep(append(log, "RemoveManager", "Alice", thief))
            elif what < 0.80 and len(thieves) > 1:
                # By themselves, or by d2: who left is not taken out.
                reader = rnd.choice(thieves[1:])
                if thief == STOLEN:
                    keep(append(log, "Remove", reader, STOLEN))
                else:
                    keep(append(log, "Leave", reader, reader))
            elif what < 0.90:
                keep(append(log, "Leave", "Alice", STOLEN))
            elif thief != STOLEN:
                keep(append(log, "Remove", "Alice", thief))
        elif kind < 0.22 and step > removal and not never_writes:
            keep(append(log, "SetDevices", STOLEN, "server"))
        elif kind < 0.24 and step > theft and not never_takes_out:
            keep(append(log, "Remove", "Alice", "server")
                 or append(log, "RemoveManager", "Alice", "server"))
        elif kind < 0.27 and step > removal:
            # Somebody with a session of Alice's, about anybody. The day may be made up.
            names = sorted(name for name in log.members if is_reader(name))
            if not names or rnd.random() < 0.33:
                names = sorted(log.members)
            since = rnd.choice((1, world.stolen_at))
            keep(server_help(log, rnd.choice(names), since, rules, count))
        elif kind < 0.36:
            client = clients[rnd.choice(("Bob", "Bob", "Carol"))]
            if client.name == "Bob" and "Alice" not in client.log.members:
                entry = keep(append(client.log, "Add", "Alice", "Bob"))
                if entry and client.knows:
                    entry.active -= {STOLEN}  # Bob names the list that he knows
            elif does := good_faith(rnd, client, readers):
                if keep(append(client.log, *does, client.name)):
                    count[f"in good faith: {does[0]}"] += 1
            elif guests < 3:
                guests += 1
                keep(append(client.log, "Add", f"Guest{guests}", client.name))
        elif kind < 0.42 and client.name in DEVICES and client.to_undo():
            keep(undo(client, rules, count))
        elif kind < 0.62 and client.log.after:
            client.advance(rnd.choice(client.log.after))
        elif kind < 0.66 and step > removal:
            client.learn()  # through a direct message, a call or another server
        elif kind < 0.82:
            if not client.may_seal():
                count["a client waits"] += not client.failed and client.waits()
                continue
            recipients = client.seal()
            added = bool(client.log.readers(recipients))
            wire.append((client.name, client.log, client.knows))
            count["sealed"] += 1
            if client.knows and STOLEN in recipients:
                count["SEALED FOR THE REMOVED DEVICE BY SOMEBODY WHO KNEW"] += 1
            if (added and client.knows and STOLEN in client.log.active and client.log.has("Alice")
                    and client.log is not client.usable):
                count["SEALED FOR ITS READER BY SOMEBODY WHO KNEW, WHILE IT COULD STILL SIGN"] += 1
            if added and client.knows and client.name in DEVICES:
                count["SEALED FOR ITS READER BY A DEVICE OF ALICE'S THAT KNEW"] += 1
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

    # Whatever branch d1 gets to see, at any version.
    reader = Client("d1", root, rules)
    reader.knows = True
    for one in logs:
        reader.log = one
        (let_in, made), (members, managers) = reader.doubts(), one.legit
        there = set(filter(is_reader, one.members - members)) - let_in
        with_role = set(filter(is_reader, one.managers - managers)) - made
        count["ALICE IS NOT ASKED ABOUT SOMEBODY WHO IS THERE BY THE THIEF"] += (
            bool(there or with_role))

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
    # Then everything is repaired: by d1, or the server for her, and else by Bob, the other manager
    d1 = Client("d1", root, rules)
    d1.knows, d1.log = True, log
    while d1.to_undo():
        let_in, made = d1.doubts()
        entry = undo(d1, rules, count)
        by = "Alice, or the server for her"
        if entry is None:
            by = "another manager has to do it"
            if let_in - made and "Alice" in d1.log.members:
                # A manager who is not asked about has the role from an honest one: that is for Bob.
                name = min(let_in - made)
                count["THE SERVER DID NOT HELP"] += (
                    d1.log.newest_add(name).signer == STOLEN and name not in d1.log.managers)
            if made:
                entry = append(d1.log, "RemoveManager", min(made), "Bob")
            else:
                entry = append(d1.log, "Remove", min(let_in), "Bob")
                took_out(d1.log, min(let_in), count)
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
    count["ITS READER IS LEFT AT THE END"] += any(map(log.readers, views))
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
