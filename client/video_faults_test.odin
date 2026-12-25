package client

import "core:testing"

// Normal builds carry no fault state at all: the hook is absent, not merely switched off.
@(test)
testVideoFaultsAreAbsentFromNormalBuilds :: proc(t: ^testing.T) {
	when HAYCHAT_TEST_FAULTS {
		testing.expect(t, size_of(ClientVideoFaults) > 0, "expected fault state in this build")
	} else {
		testing.expectf(
			t,
			size_of(ClientVideoFaults) == 0,
			"expected an empty fault struct, got %d bytes",
			size_of(ClientVideoFaults),
		)
	}
}

// check.sh runs this one in a HAYCHAT_TEST_FAULTS build. Even loss (`video-loss 0.05 even`) is
// what dev/video-proof.sh says that the server keeps a layer at: exactly one original of every 20
// at a random place, whatever repairs and NACKs come between them, which are lost by chance.
@(test)
testVideoFaultsLoseEvenly :: proc(t: ^testing.T) {
	when HAYCHAT_TEST_FAULTS {
		BLOCK :: 20
		BLOCKS :: 5000
		// Two receiver reports of the proof's camera, the least the server lowers a layer by.
		REPORTS :: 150
		faults := ClientVideoFaults {
			initialized = true,
			random      = 1,
		}
		testing.expect(t, !videoFaultsDrop(&faults, true), "expected nothing lost without a loss")
		videoFaultsSetLoss(&faults, 0.05, true)

		lost := new([BLOCK * BLOCKS]bool)
		defer free(lost)
		places: [BLOCK]int
		repairs, repairsLost := 0, 0
		for block in 0 ..< BLOCKS {
			lostInBlock := 0
			for place in 0 ..< BLOCK {
				if videoFaultsDrop(&faults, true) {
					lost[block * BLOCK + place] = true
					places[place] += 1
					lostInBlock += 1
				}
				for _ in 0 ..< (block + place) % 3 {
					repairs += 1
					repairsLost += videoFaultsDrop(&faults, false) ? 1 : 0
				}
			}
			testing.expectf(
				t,
				lostInBlock == 1,
				"expected one original of block %d lost, got %d",
				block,
				lostInBlock,
			)
		}
		for count, place in places {
			testing.expectf(
				t,
				count > BLOCKS / BLOCK * 7 / 10 && count < BLOCKS / BLOCK * 13 / 10,
				"expected about %d losses at place %d, got %d",
				BLOCKS / BLOCK,
				place,
				count,
			)
		}
		testing.expectf(
			t,
			repairsLost * 1000 > repairs * 45 && repairsLost * 1000 < repairs * 55,
			"expected about 5 %% of %d repairs lost, got %d",
			repairs,
			repairsLost,
		)
		inReports, most := 0, 0
		for isLost, index in lost {
			inReports += isLost ? 1 : 0
			if index >= REPORTS {
				inReports -= lost[index - REPORTS] ? 1 : 0
			}
			most = max(most, inReports)
		}
		testing.expectf(
			t,
			most * 100 < REPORTS * 7,
			"expected under 7 %% lost of any %d originals, got %d",
			REPORTS,
			most,
		)

		// The share holds for one that is no whole number of datagrams, and at both ends.
		videoFaultsSetLoss(&faults, 0.3, true)
		count := 0
		for _ in 0 ..< 10_000 {
			count += videoFaultsDrop(&faults, true) ? 1 : 0
		}
		testing.expectf(t, count > 2700 && count <= 3001, "expected about 3000 lost, got %d", count)
		videoFaultsSetLoss(&faults, 1, true)
		for _ in 0 ..< 100 {
			testing.expect(t, videoFaultsDrop(&faults, true), "expected everything lost at 1")
		}
		videoFaultsSetLoss(&faults, 0, true)
		testing.expect(t, !videoFaultsDrop(&faults, true), "expected nothing lost at 0")

		// By chance, the default: the same share, but more of it in some reports.
		videoFaultsSetLoss(&faults, 0.05, false)
		count, most, inReports = 0, 0, 0
		for index in 0 ..< len(lost) {
			before := index >= REPORTS && lost[index - REPORTS]
			lost[index] = videoFaultsDrop(&faults, true)
			count += lost[index] ? 1 : 0
			inReports += (lost[index] ? 1 : 0) - (before ? 1 : 0)
			most = max(most, inReports)
		}
		testing.expectf(
			t,
			count * 1000 > len(lost) * 45 && count * 1000 < len(lost) * 55,
			"expected about 5 %% of %d lost, got %d",
			len(lost),
			count,
		)
		testing.expectf(t, most * 100 > REPORTS * 10, "expected a bad run by chance, got %d", most)
	} else {
		_ = t
	}
}
