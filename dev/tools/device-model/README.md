# Device list model

Two small models of the rules in `docs/plan/2026-12-24-multi-device.md` (#86): what several devices
per account do when the server is hostile and works with whoever stole one of them. They are not
part of `check.sh` or CI. They need Python 3 and nothing else.

```sh
python3 -I dev/tools/device-model/lists.py            # device lists, section 5
python3 -I dev/tools/device-model/rooms.py            # member logs of encrypted rooms, section 8.1
python3 -I dev/tools/device-model/lists.py 60000 150  # runs, steps: the numbers in the document
python3 -I dev/tools/device-model/rooms.py 60000 120
```

With the default of 4000 runs each takes a few seconds. With 60,000 `rooms.py` takes 70 seconds on 8
threads. The seeds are fixed, so a run can be repeated.

Each program first runs the design, then the design with one rule taken away. Lines in CAPITALS are
failures. The design must have none, and every control must have some: otherwise the model would not
notice a missing rule. If either is not so, the program prints `UNEXPECTED` and exits with 1.

| | Who takes part | What the server can do |
| --- | --- | --- |
| `lists.py` | One account with up to five devices whose clocks differ, two contacts | Show any signed list to anyone; drop, delay, repeat and reorder messages; use the key of every removed device, also to name lists that do not exist |
| `rooms.py` | Alice's devices d1, d2 (stolen) and d3; Bob, a manager; Carol; Dave and Erin, who read the whole log later. Alice is a manager in half of the runs | Let d2 add readers and managers, take away Alice's role and leave in her name, with any date in the entry; let those readers add others and themselves again, leave, and remove Alice; take Alice out itself; ask for the server's help against anybody with another session of Alice's; write `SetDevices` late or never; show members different branches of the log; delay everything |

In `rooms.py` Bob and Carol also act in good faith: they take a reader out, let one in again, or
make one a manager, also one who has left. So the program does not ask whether a reader is there,
but whether they would be without the entries that the thief signed (`Log.legit`), at every version
of every branch. An honest server helps Alice when she is no manager, by its own clock, the day she
names and the 90 days.

**Not modelled:** real signatures and encodings (nothing can be signed without its key, and nothing
is ever malformed), encryption keys and their renewal, messages between Alice's own devices, a
changed rule for who may invite (`SetAccess`), Full history rooms, several removals in one room, and
wrong answers: Alice knows whom she let in. Nor does `rooms.py` have a removal without the word that
the computer was lost (then she is asked nothing), rooms that the lost computer made itself, or a
question about what it took away: people whom it took out and roles that it took from others. The
tests of `client/room_lost.odin` have those. `rooms.py` lets everybody learn a list at the moment
they hear of it. The time between the two is `lists.py`'s subject.

**Against the real code.** `common/device_model_test.odin` plays the same random events with
`common/`'s lists, merge, wrapper and member log in place of the classes here, and it is part of
`check.sh`. Change both together, and keep the controls. A rule that no test misses when it is gone
is not tested.
