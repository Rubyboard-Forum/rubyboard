# Keep the old details of watched topics

The [private move](private-moves.md) carries follows, watched forums and read positions. If you need the earlier watch details too, choose **Original watch settings** or set `PRESERVE_WATCHES=yes` on the first read. Use a stopped copy with outgoing mail off and a separate [history key](protected-history.md).

The archive can save phpBB's notification flag, a MyBB follow date or an SMF topic mute and read marker. A missing or ambiguous member or topic can prevent capture. Check the omissions before relying on the copy.

## Put back a matching setting

With the destination's history table ready, choose **Restore matching watch settings** or set `RESTORE_WATCHES=yes` for the test and approved write. It can apply an earlier setting to a watch or mute the destination can represent. It creates no subscription from history alone.

phpBB 3.0 watches stay private because a visit can make them eligible to send mail. MyBB follows return silently. A current SMF subscription takes precedence over an old mute.

Review `restorations.watches` before approval. Leave fresh capture off on the return read and compare both packages with the same key. If you need to open the original watch records with `review-history`, keep the plaintext on private encrypted storage and remove it when finished.
