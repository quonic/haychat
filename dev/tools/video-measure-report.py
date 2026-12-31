#!/usr/bin/env python3
"""Works out dev/video-measure.sh's numbers (#212) from the samples it writes.

Standard library only; run with `python3 -I`. Every command reads files in DIR that the script
wrote and appends its result to DIR/results.jsonl; `summary` prints them as Markdown tables.

Snapshots (NAME is a moment, such as cam1.before):
  DIR/NAME.time            nanoseconds of the monotonic clock when it was taken
  DIR/NAME.CLIENT.stats    the client's `video-stats` result line
  DIR/NAME.PROCESS.cpu     one line per thread: TID NAME TICKS (utime + stime, CLK_TCK ticks)

Commands:
  idle DIR BEFORE AFTER PROCESS...            CPU per process and thread name, nothing streaming
  window DIR BEFORE AFTER LABEL SENDER KIND SENDER_ID VIEWERS
                                              one stream: the sender's encoder and network half,
                                              each viewer's decoder and latency, the server
                                              (libvpx's vpx_* worker threads count with the
                                              encode thread at the sender and the receive
                                              thread at a viewer)
  loss DIR LABEL LOSS SAMPLES SENDER_ID KIND HEARD DELAY_MS
                                              one loss run: SAMPLES has `MS PHASE JSON` lines
                                              of the viewer's stats (PHASE loss or recovery),
                                              with DELAY_MS added to the round trip
  detail DIR LABEL SAMPLES SENDER_ID KIND     a screen with large keyframes from its start:
                                              `MS ROLE JSON` lines, ROLE start (no stats),
                                              viewer or sender
  bitrate DIR LABEL KIND SAMPLES              `MS PHASE TARGET JSON` lines of the sender's stats
  relay DIR BEFORE AFTER SENDERS VIEWERS      the server at the total budget: comma lists
  summary DIR                                 Markdown tables of everything above
"""

import json
import os
import sys

CLK_TCK = os.sysconf("SC_CLK_TCK")


def read_time(directory, name):
    with open(os.path.join(directory, name + ".time")) as handle:
        return int(handle.read().strip())


def read_stats(directory, name, client):
    with open(os.path.join(directory, f"{name}.{client}.stats")) as handle:
        return json.loads(handle.read())


def read_cpu(directory, name, process):
    threads = {}
    path = os.path.join(directory, f"{name}.{process}.cpu")
    if not os.path.exists(path):
        return threads
    with open(path) as handle:
        for line in handle:
            parts = line.split()
            if len(parts) == 3:
                threads[parts[0]] = (parts[1], int(parts[2]))
    return threads


def cpu_percent(directory, before, after, process, seconds):
    """Per thread name: percent of one core over the window, and the process total."""
    start = read_cpu(directory, before, process)
    end = read_cpu(directory, after, process)
    groups = {}
    total = 0.0
    for tid, (name, ticks) in end.items():
        previous = start.get(tid, (name, 0))[1]
        share = 100.0 * (ticks - previous) / CLK_TCK / seconds
        groups[name] = groups.get(name, 0.0) + share
        total += share
    return {"threads": groups, "total": total}


def append_result(directory, result):
    with open(os.path.join(directory, "results.jsonl"), "a") as handle:
        handle.write(json.dumps(result) + "\n")


def load_results(directory):
    results = []
    path = os.path.join(directory, "results.jsonl")
    if os.path.exists(path):
        with open(path) as handle:
            results = [json.loads(line) for line in handle if line.strip()]
    return results


def idle_rates(directory):
    for result in load_results(directory):
        if result["type"] == "idle":
            return result["processes"]
    return {}


def local_entry(stats, kind):
    for entry in stats.get("local", []):
        if entry.get("kind") == kind:
            return entry
    return {}


def remote_entry(stats, user_id, kind):
    for entry in stats.get("remote", []):
        if entry.get("userID") == user_id and entry.get("kind") == kind:
            return entry
    return {}


def libvpx(cpu, prefix):
    """libvpx's own worker threads (vpx_enc_worker, vpx_tile_worker, ...)."""
    return sum(share for name, share in cpu["threads"].items() if name.startswith(prefix))


def delta(after, before, key):
    return after.get(key, 0) - before.get(key, 0)


def over_idle(cpu, idle, name):
    """The thread group's share minus what it used with nothing streaming."""
    base = idle.get("threads", {}).get(name, 0.0) if idle else 0.0
    return max(cpu["threads"].get(name, 0.0) - base, 0.0)


def command_idle(directory, before, after, processes):
    seconds = (read_time(directory, after) - read_time(directory, before)) / 1e9
    result = {"type": "idle", "seconds": seconds, "processes": {}}
    for process in processes:
        result["processes"][process] = cpu_percent(directory, before, after, process, seconds)
    append_result(directory, result)
    for process, cpu in result["processes"].items():
        print(f"    idle {process}: {cpu['total']:.1f} % of a core")


def command_window(directory, before, after, label, sender, kind, sender_id, viewers):
    seconds = (read_time(directory, after) - read_time(directory, before)) / 1e9
    idle = idle_rates(directory)
    sender_before = local_entry(read_stats(directory, before, sender), kind)
    sender_after = local_entry(read_stats(directory, after, sender), kind)
    encoded = delta(sender_after, sender_before, "framesEncoded")
    sender_cpu = cpu_percent(directory, before, after, sender, seconds)
    result = {
        "type": "window",
        "label": label,
        "kind": kind,
        "seconds": seconds,
        "sender": {
            "width": sender_after.get("width", 0),
            "height": sender_after.get("height", 0),
            "targetKbps": sender_after.get("targetKbps", 0),
            "fps": encoded / seconds,
            "keyframes": delta(sender_after, sender_before, "keyframes"),
            "sentKbps": 8 * delta(sender_after, sender_before, "bytesSent") / seconds / 1000,
            "encodeMs": delta(sender_after, sender_before, "encodeTotalUS") / max(encoded, 1) / 1000,
            "encodeMaxMs": sender_after.get("encodeMaxUS", 0) / 1000,
            "paceMs": delta(sender_after, sender_before, "paceWaitTotalMS") / max(encoded, 1),
            "convertMs": delta(sender_after, sender_before, "convertTotalUS")
            / max(delta(sender_after, sender_before, "framesCaptured"), 1)
            / 1000,
            "replaced": delta(sender_after, sender_before, "framesReplaced"),
            "cpuCapture": sender_cpu["threads"].get("hc-vcapture", 0.0),
            "cpuEncode": sender_cpu["threads"].get("hc-vencode", 0.0) + libvpx(sender_cpu, "vpx_"),
            "cpuNetwork": over_idle(sender_cpu, idle.get(sender), "hc-network"),
            "cpuTotal": max(sender_cpu["total"] - idle.get(sender, {}).get("total", 0.0), 0.0),
            "cpuThreads": sender_cpu["threads"],
        },
        "viewers": [],
    }
    for viewer in viewers:
        viewer_before = remote_entry(read_stats(directory, before, viewer), sender_id, kind)
        viewer_after = remote_entry(read_stats(directory, after, viewer), sender_id, kind)
        decoded = delta(viewer_after, viewer_before, "framesDecoded")
        viewer_cpu = cpu_percent(directory, before, after, viewer, seconds)
        result["viewers"].append(
            {
                "name": viewer,
                "fps": decoded / seconds,
                "kbps": 8 * delta(viewer_after, viewer_before, "bytes") / seconds / 1000,
                "lost": delta(viewer_after, viewer_before, "framesLost"),
                "decodeErrors": delta(viewer_after, viewer_before, "decodeErrors"),
                "decodeMs": delta(viewer_after, viewer_before, "decodeTotalUS")
                / max(decoded, 1)
                / 1000,
                "decodeMaxMs": viewer_after.get("decodeMaxUS", 0) / 1000,
                "latencyCount": viewer_after.get("latencyCount", 0),
                "latencyMeanMs": viewer_after.get("latencyMeanUS", 0) / 1000,
                "latencyP50Ms": viewer_after.get("latencyP50US", 0) / 1000,
                "latencyP95Ms": viewer_after.get("latencyP95US", 0) / 1000,
                "latencyMaxMs": viewer_after.get("latencyMaxUS", 0) / 1000,
                "unreadable": delta(viewer_after, viewer_before, "patternUnreadable"),
                "cpuReceive": viewer_cpu["threads"].get("hc-vreceive", 0.0)
                + libvpx(viewer_cpu, "vpx_"),
                "cpuNetwork": over_idle(viewer_cpu, idle.get(viewer), "hc-network"),
                "cpuTotal": max(viewer_cpu["total"] - idle.get(viewer, {}).get("total", 0.0), 0.0),
                "cpuThreads": viewer_cpu["threads"],
            }
        )
    server_cpu = cpu_percent(directory, before, after, "server", seconds)
    result["server"] = {
        "cpuNetwork": over_idle(server_cpu, idle.get("server"), "hc-network"),
        "cpuTotal": max(server_cpu["total"] - idle.get("server", {}).get("total", 0.0), 0.0),
        "cpuThreads": server_cpu["threads"],
    }
    append_result(directory, result)
    s = result["sender"]
    print(
        f"    {label}: {s['width']}x{s['height']} {s['fps']:.1f} fps, sent {s['sentKbps']:.0f} kbps"
        f" (target {s['targetKbps']}), encode {s['encodeMs']:.2f} ms/frame (max"
        f" {s['encodeMaxMs']:.1f}), pacing {s['paceMs']:.2f} ms/frame, convert {s['convertMs']:.2f} ms/frame, CPU capture"
        f" {s['cpuCapture']:.1f} % encode {s['cpuEncode']:.1f} % network +{s['cpuNetwork']:.1f} %"
        f" process +{s['cpuTotal']:.1f} %"
    )
    print(f"      sender threads: {format_threads(s['cpuThreads'])}")
    for v in result["viewers"]:
        print(
            f"      {v['name']}: {v['fps']:.1f} fps decoded, {v['kbps']:.0f} kbps, decode"
            f" {v['decodeMs']:.2f} ms/frame (max {v['decodeMaxMs']:.1f}), latency p50"
            f" {v['latencyP50Ms']:.1f} p95 {v['latencyP95Ms']:.1f} max {v['latencyMaxMs']:.1f} ms"
            f" ({v['latencyCount']} pictures), CPU receive {v['cpuReceive']:.1f} % network"
            f" +{v['cpuNetwork']:.1f} % process +{v['cpuTotal']:.1f} %, lost {v['lost']},"
            f" unreadable {v['unreadable']}"
        )
        print(f"        threads: {format_threads(v['cpuThreads'])}")
    print(
        f"      server: network thread +{result['server']['cpuNetwork']:.1f} %, process"
        f" +{result['server']['cpuTotal']:.1f} %"
    )


def format_threads(threads):
    return ", ".join(
        f"{name} {share:.1f}" for name, share in sorted(threads.items(), key=lambda i: -i[1])
        if share >= 0.05
    )


def read_samples(path, fields):
    samples = []
    with open(path) as handle:
        for line in handle:
            parts = line.split(" ", fields)
            if len(parts) == fields + 1:
                samples.append(parts[:fields] + [json.loads(parts[fields])])
    return samples


def command_loss(directory, label, loss, samples_path, sender_id, kind, heard, delay):
    samples = read_samples(samples_path, 2)
    lossy = [(int(ms), stats) for ms, phase, stats in samples if phase == "loss"]
    recovery = [(int(ms), stats) for ms, phase, stats in samples if phase == "recovery"]

    def entry(stats):
        return remote_entry(stats, int(sender_id), kind)

    first_ms, first = lossy[0]
    last_ms, last = lossy[-1]
    seconds = (last_ms - first_ms) / 1000
    decoded = delta(entry(last), entry(first), "framesDecoded")
    layers = [entry(stats).get("layer", -1) for _, stats in lossy[1:]]
    waiting = sum(1 for _, stats in lossy[1:] if entry(stats).get("waitingForKeyframe"))
    # The longest run of samples (about a second each) with no new picture.
    frozen = longest = 0
    previous = entry(first).get("framesDecoded", 0)
    for _, stats in lossy[1:]:
        now = entry(stats).get("framesDecoded", 0)
        frozen = frozen + 1 if now == previous else 0
        longest = max(longest, frozen)
        previous = now
    recovered_ms = None
    for ms, stats in recovery:
        e = entry(stats)
        if e.get("layer") == 2 and not e.get("waitingForKeyframe"):
            recovered_ms = ms - recovery[0][0] if recovery else None
            break
    sent_frames = delta(entry(last), entry(first), "framesComplete") + delta(
        entry(last), entry(first), "framesIncomplete"
    )
    result = {
        "type": "loss",
        "label": label,
        "loss": float(loss),
        "delayMs": int(delay),
        "seconds": seconds,
        "fps": decoded / seconds if seconds else 0,
        "lost": delta(entry(last), entry(first), "framesLost"),
        "incomplete": delta(entry(last), entry(first), "framesIncomplete"),
        "keyframes": delta(entry(last), entry(first), "keyframes"),
        "requests": delta(entry(last), entry(first), "keyframeRequests"),
        "heard": int(heard),
        "meanLayer": sum(max(layer, 0) for layer in layers) / max(len(layers), 1),
        "waitingShare": waiting / max(len(layers), 1),
        "longestFreeze": longest,
        "recoverySeconds": None if recovered_ms is None else recovered_ms / 1000,
        "framesSeen": sent_frames,
        "fragmentsLost": delta(entry(last), entry(first), "fragmentsLost"),
        "fragmentsAsked": delta(entry(last), entry(first), "fragmentsAsked"),
        "fragmentsRepaired": delta(entry(last), entry(first), "fragmentsRepaired"),
        "framesRepaired": delta(entry(last), entry(first), "framesRepaired"),
        "nacks": delta(entry(last), entry(first), "nacksSent"),
        "repairRttMs": entry(last).get("repairRTTMS", 0),
    }
    append_result(directory, result)
    recovery_text = (
        "never (within the wait)"
        if result["recoverySeconds"] is None
        else f"{result['recoverySeconds']:.1f} s"
    )
    print(
        f"    {label} at {100 * result['loss']:.0f} % loss, +{result['delayMs']} ms:"
        f" {result['fps']:.1f} fps decoded,"
        f" {result['lost']} frames lost, {result['fragmentsLost']} fragments lost"
        f" ({result['fragmentsAsked']} asked for in {result['nacks']} NACKs,"
        f" {result['fragmentsRepaired']} repaired, {result['framesRepaired']} frames saved, round"
        f" trip {result['repairRttMs']} ms), {result['keyframes']} keyframes received,"
        f" {result['requests']} keyframe requests sent ({result['heard']} reached the sender),"
        f" mean layer {result['meanLayer']:.1f}, waiting for a keyframe"
        f" {100 * result['waitingShare']:.0f} % of the time, longest freeze"
        f" {result['longestFreeze']} s, back at the top layer after {recovery_text}"
    )


def command_detail(directory, label, samples_path, sender_id, kind):
    start = ended = first_picture = None
    viewer, sender, message = {}, {}, ""
    for ms, role, stats in read_samples(samples_path, 2):
        if role == "start":
            start = ended = int(ms)
        elif role == "viewer":
            viewer = remote_entry(stats, int(sender_id), kind)
            ended = int(ms)
            if first_picture is None and viewer.get("framesDecoded", 0) > 0:
                first_picture = (ended - start) / 1000
        else:
            sender = local_entry(stats, kind)
            message = stats.get("error", "")
    seconds = max(ended - start, 1) / 1000
    encoded = max(sender.get("framesEncoded", 0), 1)
    result = {
        "type": "detail",
        "label": label,
        "firstPictureSeconds": first_picture,
        "fps": viewer.get("framesDecoded", 0) / seconds,
        "sentKbps": sender.get("bytesSent", 0) * 8 / 1000 / seconds,
        "framesEncoded": sender.get("framesEncoded", 0),
        "keyframes": sender.get("keyframes", 0),
        "tooLarge": sender.get("framesTooLarge", 0),
        "undecodable": sender.get("framesUndecodable", 0),
        "repeated": sender.get("encodesRepeated", 0),
        "encodeMeanMs": sender.get("encodeTotalUS", 0) / encoded / 1000,
        "encodeMaxMs": sender.get("encodeMaxUS", 0) / 1000,
        "message": message,
    }
    append_result(directory, result)
    picture = "no picture" if first_picture is None else f"picture after {first_picture:.1f} s"
    print(
        f"    {label}: {picture}, {result['fps']:.1f} fps, {result['sentKbps']:.0f} kbps sent;"
        f" {result['framesEncoded']} frames, {result['keyframes']} keyframes,"
        f" {result['tooLarge']} too large, {result['undecodable']} held back,"
        f" {result['repeated']} encodes more; encode {result['encodeMeanMs']:.0f} ms"
        f" (max {result['encodeMaxMs']:.0f}){'; ' + message if message else ''}"
    )


def command_bitrate(directory, label, kind, samples_path):
    samples = read_samples(samples_path, 3)
    phases = []
    for ms, phase, target, stats in samples:
        entry = local_entry(stats, kind)
        if not phases or phases[-1]["phase"] != phase:
            phases.append({"phase": phase, "target": int(target), "start": int(ms), "points": []})
        phases[-1]["points"].append((int(ms), entry.get("sentKbps", 0), entry.get("targetKbps", 0)))
    result = {"type": "bitrate", "label": label, "phases": []}
    for phase in phases:
        target = phase["target"]
        settled = None
        for ms, sent, _ in phase["points"]:
            if abs(sent - target) <= 0.15 * target:
                settled = (ms - phase["start"]) / 1000
                break
        steady = [sent for ms, sent, _ in phase["points"] if ms - phase["start"] >= 4000]
        result["phases"].append(
            {
                "target": target,
                "heardTarget": phase["points"][-1][2],
                "settleSeconds": settled,
                "meanKbps": sum(steady) / len(steady) if steady else 0,
                "maxKbps": max(steady) if steady else 0,
                "minKbps": min(steady) if steady else 0,
            }
        )
    append_result(directory, result)
    for phase in result["phases"]:
        settle = "not within the phase" if phase["settleSeconds"] is None else f"{phase['settleSeconds']:.0f} s"
        print(
            f"    {label} target {phase['target']} kbps: within 15 % after {settle}; then"
            f" mean {phase['meanKbps']:.0f} (min {phase['minKbps']}, max {phase['maxKbps']}) kbps"
        )


def command_relay(directory, before, after, senders, viewers):
    seconds = (read_time(directory, after) - read_time(directory, before)) / 1e9
    idle = idle_rates(directory)
    streams = []
    for sender in senders:
        stats = read_stats(directory, after, sender)
        for entry in stats.get("local", []):
            if entry.get("status") == "live":
                streams.append(
                    {"sender": sender, "kind": entry["kind"], "targetKbps": entry.get("targetKbps", 0)}
                )
    datagrams = 0
    payload = 0
    layers = []
    for viewer in viewers:
        start = read_stats(directory, before, viewer)
        end = read_stats(directory, after, viewer)
        datagrams += end["network"]["datagramsReceived"] - start["network"]["datagramsReceived"]
        for entry in end.get("remote", []):
            match = remote_entry(start, entry["userID"], entry["kind"])
            payload += entry.get("bytes", 0) - match.get("bytes", 0)
            layers.append(entry.get("layer", -1))
    server_cpu = cpu_percent(directory, before, after, "server", seconds)
    result = {
        "type": "relay",
        "seconds": seconds,
        "streams": streams,
        "viewers": len(viewers),
        "datagramsPerSecond": datagrams / seconds,
        "payloadMbps": 8 * payload / seconds / 1e6,
        "allocatedMbps": sum(s["targetKbps"] for s in streams) * len(viewers) / 1000,
        "topLayerShare": sum(1 for layer in layers if layer == 2) / max(len(layers), 1),
        "cpuNetwork": over_idle(server_cpu, idle.get("server"), "hc-network"),
        "cpuTotal": max(server_cpu["total"] - idle.get("server", {}).get("total", 0.0), 0.0),
        "cpuThreads": server_cpu["threads"],
    }
    append_result(directory, result)
    print(
        f"    relay: {len(streams)} streams to {len(viewers)} viewers, targets"
        f" {', '.join(str(s['targetKbps']) for s in streams)} kbps ({result['allocatedMbps']:.1f}"
        f" Mbps allocated), viewers received {result['datagramsPerSecond']:.0f} datagrams/s,"
        f" {result['payloadMbps']:.1f} Mbps of payload; server network thread"
        f" +{result['cpuNetwork']:.1f} %, process +{result['cpuTotal']:.1f} %"
    )
    print(f"      server threads: {format_threads(server_cpu['threads'])}")


def command_summary(directory):
    results = load_results(directory)
    windows = [r for r in results if r["type"] == "window"]
    if windows:
        print("| Stream | Sent | Encode | Pacing | Convert | Sender CPU (capture / encode / network) |"
              " Decode | Receiver CPU (receive / network) | Latency p50 / p95 / max | Server network |")
        print("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
        for w in windows:
            s = w["sender"]
            decode = " · ".join(f"{v['decodeMs']:.2f} ms" for v in w["viewers"])
            receive = " · ".join(
                f"{v['cpuReceive']:.1f} / +{v['cpuNetwork']:.1f} %" for v in w["viewers"]
            )
            latency = " · ".join(
                f"{v['latencyP50Ms']:.0f} / {v['latencyP95Ms']:.0f} / {v['latencyMaxMs']:.0f} ms"
                for v in w["viewers"]
            )
            print(
                f"| {w['label']} | {s['fps']:.1f} fps, {s['sentKbps']:.0f} kbps (target"
                f" {s['targetKbps']}) | {s['encodeMs']:.2f} ms | {s['paceMs']:.2f} ms | {s['convertMs']:.2f} ms |"
                f" {s['cpuCapture']:.1f} / {s['cpuEncode']:.1f} / +{s['cpuNetwork']:.1f} % |"
                f" {decode} | {receive} | {latency} | +{w['server']['cpuNetwork']:.1f} % |"
            )
    losses = [r for r in results if r["type"] == "loss"]
    if losses:
        print()
        print("| Stream | Added round trip | Loss | Decoded | Frames lost | Fragments lost / repaired"
              " | Keyframes (received) | Requests (sent / heard)"
              " | Mean layer | Waiting for a keyframe | Longest freeze | Back at the top layer |")
        print("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
        for r in losses:
            recovery = "–" if r["recoverySeconds"] is None else f"{r['recoverySeconds']:.0f} s"
            print(
                f"| {r['label']} | {r['delayMs']} ms | {100 * r['loss']:.0f} % |"
                f" {r['fps']:.1f} fps | {r['lost']} |"
                f" {r['fragmentsLost']} / {r['fragmentsRepaired']} |"
                f" {r['keyframes']} | {r['requests']} / {r['heard']} | {r['meanLayer']:.1f} |"
                f" {100 * r['waitingShare']:.0f} % | {r['longestFreeze']} s | {recovery} |"
            )
    bitrates = [r for r in results if r["type"] == "bitrate"]
    if bitrates:
        print()
        print("| Stream | Target | Within 15 % after | Sent afterwards (mean, min–max) |")
        print("| --- | --- | --- | --- |")
        for r in bitrates:
            for p in r["phases"]:
                settle = "–" if p["settleSeconds"] is None else f"{p['settleSeconds']:.0f} s"
                print(
                    f"| {r['label']} | {p['target']} kbps | {settle} | {p['meanKbps']:.0f}"
                    f" ({p['minKbps']}–{p['maxKbps']}) kbps |"
                )
    details = [r for r in results if r["type"] == "detail"]
    if details:
        print()
        print(
            "| Screen at 50 Mbit/s | First picture | Decoded | Sent | Keyframes | Too large |"
            " Encoded again | Encode mean / max |"
        )
        print("| --- | --- | --- | --- | --- | --- | --- | --- |")
        for r in details:
            first = r["firstPictureSeconds"]
            print(
                f"| {r['label']} | {'none' if first is None else f'{first:.1f} s'} |"
                f" {r['fps']:.1f} fps | {r['sentKbps'] / 1000:.1f} Mbit/s |"
                f" {r['keyframes']} of {r['framesEncoded']} | {r['tooLarge']} |"
                f" {r['repeated']} | {r['encodeMeanMs']:.0f} / {r['encodeMaxMs']:.0f} ms |"
            )
    for r in (r for r in results if r["type"] == "relay"):
        print()
        print(
            f"Relay: {len(r['streams'])} streams to {r['viewers']} viewers, targets"
            f" {', '.join(str(s['targetKbps']) for s in r['streams'])} kbps"
            f" ({r['allocatedMbps']:.1f} Mbps allocated), {r['datagramsPerSecond']:.0f}"
            f" datagrams/s and {r['payloadMbps']:.1f} Mbps of payload received, top layer"
            f" {100 * r['topLayerShare']:.0f} % of streams; server network thread"
            f" +{r['cpuNetwork']:.1f} % of a core, process +{r['cpuTotal']:.1f} %."
        )


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    command, args = argv[1], argv[2:]
    if command == "idle":
        command_idle(args[0], args[1], args[2], args[3:])
    elif command == "window":
        command_window(
            args[0], args[1], args[2], args[3], args[4], args[5], int(args[6]),
            [v for v in args[7].split(",") if v],
        )
    elif command == "loss":
        command_loss(args[0], args[1], args[2], args[3], args[4], args[5], args[6], args[7])
    elif command == "detail":
        command_detail(args[0], args[1], args[2], args[3], args[4])
    elif command == "bitrate":
        command_bitrate(args[0], args[1], args[2], args[3])
    elif command == "relay":
        command_relay(
            args[0], args[1], args[2], args[3].split(","), [v for v in args[4].split(",") if v]
        )
    elif command == "summary":
        command_summary(args[0])
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
