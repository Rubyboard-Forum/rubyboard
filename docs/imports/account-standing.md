# Why an imported account is waiting for review

Open the imported accounts list in **Administration** and choose **Standing review required**. The owner can check the original warning scores, restrictions and known board settings. An account on this list can't receive or redeem a claim code.

- **SMF** checks the mute threshold first, then the post-moderation threshold. Other positive scores can need a warning or settings review. A threshold of zero is disabled.
- **phpBB** can flag an account still marked as newly registered, even if the configured post limit has changed. A stored warning count above zero also needs review.
- **MyBB** checks consent, then posting restrictions, then warning points. A leftover deadline can hold the account even if its date has passed.

Malformed values can also leave the policy unclear. Check how the account behaves on a stopped copy of the old forum. A warning or deadline here tells you what the reader found. No sanctions, warnings or privileges are applied from this list.

Resolve any stale restriction on the source, then take a fresh snapshot and try the [private move](private-moves.md) again. The review screen has no override. Check the separate [access and ban rules](moving-access.md) before enabling any account.
