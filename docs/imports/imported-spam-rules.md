# Pick which old word and name rules to keep

Bring over [community history](community-history.md) with `PRESERVE_COMMUNITY=yes` and the private history key on the first read. Imported lists stay private until you choose rules for this board.

In **Administration → Spam protection → Imported words and names**, choose **Forum words** or **Reserved names** and select **Review**. Check the original text, edit the local wording if needed and choose **Add local rule**.

Tick **Enable this rule** when it's ready. Each original can have one local copy.

## What happens when a rule matches?

- **Forum words** from supported phpBB and MyBB lists send new topics, replies and polls to **Pending posts** with their text intact. Pick **Matched a forum word rule** to find them. A rule for `art` catches `Art!` and skips `cart`. It also checks quoted and formatted source text.
- **Reserved names** from phpBB ask the person signing up or changing their name to choose another. Existing members can keep their names.

You can enable up to 50 word rules, each up to 120 plain-text characters with at least one letter or digit. Wildcards, markup and MyBB regex entries stay in the archive.

Test a common word on a copy first. It might catch more replies than you think.

Use **Local copies → Edit copy** to change or disable a rule. Turning it off leaves posts already queued for a moderator to decide. [Spam protection](../moderation/spam-protection.md) explains the other checks.
