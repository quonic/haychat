#!/usr/bin/env python3
"""Device lists against a hostile server (docs/plan/2026-12-24-multi-device.md, section 5).

Standard library only; run with `python3 -I`. See README.md for what is and is not modelled.

One account adds and removes devices on computers that do not always know of each other's changes.
Two contacts seal for it. The server shows any signed list to anyone, drops, delays, repeats and
reorders messages, and holds the keys of every removed device (the thief), with which it also names
lists that do not exist. Signatures are symbolic: nothing can be signed without the key.

The rules, each of which one of the controls takes away:

  merge   a client keeps the union of all lists it verified, and a removal in any of them is final
  names   whatever a device signs names the sender's newest lists by hash
  hold    a name the reader does not know stops everything to and from that account until the
          list is there
  final   what a removed device names counts for nothing, so nobody waits for it, and a wait ends
          when every device that gave the name is known to be removed
"""

import collections
import hashlib
import multiprocessing
import random
import sys

RULES = {"names": "newest", "merge": True, "hold": "both", "final": True}
CONTROLS = [
    ("the design", {}),
    ("messages name no list", {"names": "none"}),
    ("messages name one list only", {"names": "one"}),
    ("messages carry a number instead of a hash", {"names": "number"}),
    ("the newest list replaces the older ones", {"merge": False}),
    ("a missing list holds only what is sealed", {"hold": "sealing"}),
    ("what a removed device names is waited for", {"final": False}),
]


class DeviceList:
    """entries: device -> (addedAt, removedAt), removedAt 0 while active."""

    def __init__(self, entries, created_at, number):
        self.entries = dict(entries)
        self.number = number  # only for the control that uses version numbers
        content = repr((created_at, sorted(self.entries.items())))
        self.hash = hashlib.sha256(content.encode()).hexdigest()[:32]

    def contains(self, other):
        """Whether everything `other` says is also said here, times included."""
        for device, (added, removed) in other.entries.items():
            if device not in self.entries:
                return False
            own_added, own_removed = self.entries[device]
            if own_added > added:
                return False
            if removed and not (own_removed and own_removed <= removed):
                return False
        return True


def merge(into, entries):
    for device, (added, removed) in entries.items():
        if device in into:
            old_added, old_removed = into[device]
            added = min(added, old_added)
            if removed and old_removed:
                removed = min(removed, old_removed)
            else:
                removed = removed or old_removed
        into[device] = (added, removed)


class KnownLists:
    def __init__(self, lists, rules=RULES):
        self.rules, self.lists, self.merged = rules, {}, {}
        for device_list in lists:
            self.learn(device_list)

    def learn(self, device_list):
        if device_list.hash in self.lists:
            return
        if not self.rules["merge"]:
            if self.lists and device_list.number <= self.number():
                return
            self.merged = {}
        self.lists[device_list.hash] = device_list
        merge(self.merged, device_list.entries)

    def number(self):
        return max(known.number for known in self.lists.values())

    def newest(self):
        """The lists no other known list contains; of equal ones the one with the smallest hash."""
        known = list(self.lists.values())
        return [
            one for one in known
            if not any(
                other is not one and other.contains(one)
                and not (one.contains(other) and one.hash < other.hash)
                for other in known
            )
        ]

    def active(self):
        return {device for device, (_, removed) in self.merged.items() if not removed}

    def is_removed(self, device):
        return bool(self.merged.get(device, (0, 0))[1])


class Contact(KnownLists):
    def __init__(self, lists, rules):
        super().__init__(lists, rules)
        self.missing = {}  # hash -> the devices that named this list, which is not there yet
        self.told = collections.defaultdict(set)  # device -> the removals it gave proof of

    def named(self, lists, by):
        how = self.rules["names"]
        if how == "none":
            lists = []
        elif how == "one":
            lists = [max(lists, key=lambda one: one.number)]
        elif how == "number":
            lists = [one for one in lists if one.number > self.number()]
        for one in lists:
            if one.hash not in self.lists:
                self.missing.setdefault(one.hash, set()).add(by)

    def learn(self, device_list):
        super().learn(device_list)
        if hasattr(self, "missing"):
            self.missing.pop(device_list.hash, None)
            if self.rules["final"]:
                for one in [one for one in self.missing if self.held_by_removed(one)]:
                    del self.missing[one]

    def held_by_removed(self, one):
        return all(self.is_removed(device) for device in self.missing[one])

    def proven(self):
        """The removals it has had proof of, not counting what a removed device said."""
        return {gone for device, removals in self.told.items() if not self.is_removed(device)
                for gone in removals}

    def recipients(self):
        return None if self.missing else self.active()


def run(job):
    seed, rules, steps = job
    rnd, count = random.Random(seed), collections.Counter()
    first = DeviceList({"KA": (1, 2), "d1": (1, 0), "d2": (1, 0)}, 1, 1)
    signed, wire, removed, next_device = [first], [], set(), 3
    devices = {name: KnownLists([first]) for name in ("d1", "d2")}
    contacts = {name: Contact([first], rules) for name in "BC"}

    def sign(name, change, now):
        own = devices[name]
        entries = dict(own.merged)
        for device in change:
            entries[device] = (entries[device][0], now) if device in entries else (now, 0)
        device_list = DeviceList(entries, now, own.number() + 1)
        own.learn(device_list)
        signed.append(device_list)
        removed.update(device for device, (_, gone) in entries.items() if gone)

    for step in range(steps):
        # the computers' clocks differ by up to 20 steps
        now, kind = 100 + step + rnd.randrange(20), rnd.random()
        working = [name for name in devices if not devices[name].is_removed(name)]
        thieves = sorted(removed - {"KA"})
        if kind < 0.12 and working:
            name = rnd.choice(working)
            others = sorted(devices[name].active() - {name})
            if others and rnd.random() < 0.5:
                sign(name, [rnd.choice(others)], now)
                count["removals"] += 1
            elif len(others) < 4 and next_device < 40:
                sign(name, [f"d{next_device}"], now)
                devices[f"d{next_device}"] = KnownLists(devices[name].lists.values())
                next_device += 1
        elif kind < 0.24 and working:
            devices[rnd.choice(working)].learn(rnd.choice(signed))
        elif kind < 0.44 and working:
            name = rnd.choice(working)
            newest = devices[name].newest()
            count["messages that name two or more lists"] += len(newest) > 1
            gone = frozenset(d for d in devices[name].merged if devices[name].is_removed(d))
            wire.append((name, newest, gone))
        elif kind < 0.52 and thieves:
            made_up = DeviceList({}, f"made up in step {step}", 0)
            named = rnd.choice(signed) if rnd.random() < 0.5 else made_up
            wire.append((rnd.choice(thieves), [named], None))
        elif kind < 0.72 and wire:
            sender, lists, gone = rnd.choice(wire)
            contact = contacts[rnd.choice("BC")]
            if contact.is_removed(sender):
                count["message of a removed device refused"] += 1
                if not rules["final"]:
                    contact.named(lists, sender)
                continue
            contact.named(lists, sender)
            if gone is not None:
                contact.told[sender] |= gone
            elif rules["hold"] == "both" and contact.missing:
                count["thief's message waits for a list"] += 1
            elif sender in contact.proven():
                count["THIEF'S MESSAGE SHOWN AFTER PROOF"] += 1
            else:
                count["thief's message shown to a contact not yet told"] += 1
        elif kind < 0.82:
            contacts[rnd.choice("BC")].learn(rnd.choice(signed))
        else:
            contact = contacts[rnd.choice("BC")]
            recipients = contact.recipients()
            if recipients is None:
                count["sealing waits for a list"] += 1
                count["WAITS ONLY FOR WHAT REMOVED DEVICES NAMED"] += all(
                    contact.held_by_removed(one) for one in contact.missing)
            else:
                count["sealed"] += 1
                count["SEALED FOR A REMOVED DEVICE AFTER PROOF"] += bool(
                    recipients & contact.proven())

    for contact in contacts.values():  # an honest server at last
        for device_list in signed:
            contact.learn(device_list)
        count["REMOVED DEVICE STILL TRUSTED AT THE END"] += bool(contact.active() & removed)
        count["STILL WAITING AT THE END"] += contact.recipients() is None
        if rules["merge"]:  # the newest lists say all that the others say
            merged = {}
            for device_list in contact.newest():
                merge(merged, device_list.entries)
            count["NEWEST LISTS DO NOT SAY EVERYTHING"] += merged != contact.merged
    count["CONTACTS DISAGREE AT THE END"] += contacts["B"].merged != contacts["C"].merged
    return count


def main():
    runs = int(sys.argv[1]) if len(sys.argv) > 1 else 4000
    steps = int(sys.argv[2]) if len(sys.argv) > 2 else 150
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
