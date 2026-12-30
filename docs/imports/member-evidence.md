# Keep an old contact address and username

A move to a PHP board creates disabled accounts with placeholder addresses. If a username is taken, the imported account gets an alias and the existing member keeps their account.

Verify ownership separately before handing out a claim code. Earlier addresses and names alone can't grant access.

Set up [protected history](protected-history.md) on the stopped destination before the first write. Use its key for the test write, approval and return read. This lets a registered member's old email or handle come back with the same verified account.

After importing, check `member_evidence` in the history totals and compare `member_email` and `earlier_name` against the ID receipt. A changed account name, registration date or group can prevent recovery. A newly entered address on the old board travels as its current value.

Keep the private directory encrypted and away from the web root. The offline records can contain readable addresses. RubyBoard keeps these details encrypted and separate from sign-in. A completed claim clears the old contact and login name.

## Remove a saved copy

Find the destination member number in the receipt. On a stopped copy, use `OFFLINE_COPY=yes`, `PROFILE_MEMBER` and `forget-profile` with that board's key. Check the count before using its approval digest.

This removes the protected contact, earlier name, archived profile fields, signature original and [earlier visibility choices](member-visibility.md) for that member. Review the current profile, other archives and earlier backups separately.
