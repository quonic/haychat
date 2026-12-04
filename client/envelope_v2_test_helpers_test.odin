package client

import "../common"

// What the server hands userID of a sealed envelope (protocol 40, split delivery): the core and
// userID's own wrap of a version 2 envelope (no wrap when it names no wrap for userID), or a
// version 1 envelope whole. Both are copies the caller owns (delete them).
testEnvelopeSplitFor :: proc(full: []u8, userID: int) -> (core: []u8, wrap: []u8) {
	envelope, wraps, err := common.checkEnvelopeV2Structure(full)
	if err != .None {
		core = make([]u8, len(full))
		copy(core, full)
		return
	}
	core = make([]u8, len(full) - len(wraps))
	copy(core, full[:len(core)])
	if index, found := common.SealedEnvelope_recipientIndex(envelope, userID); found {
		own := common.envelopeV2Wrap(wraps, index)
		wrap = make([]u8, len(own))
		copy(wrap, own)
	}
	return
}
