# Report a post or ask for a second look

Sign in, choose **Report** on someone else's post, pick a reason and add useful context. **Other** needs an explanation. You get one open report per post in each forum. If the post changes while the form is open, read the new version before submitting.

Check **My reports** in your member menu for status. If the case is about a private message, [report it from Messages](../members/messages.md). If an owner is involved or nobody can review independently, use the separate abuse contact when one is listed.

A warning appears under **Warnings** with the moderator's explanation. Choose **Mark read** to clear the indicator or **Appeal warning** to ask for a second look. You can appeal once per warning. The decision and its explanation appear as a new update.

## Review a report or appeal

1. In **Moderation center**, open the case and choose **Claim report**. Leave cases involving you as author or reporter to someone else. Compare the saved copy with the live post and keep any private details in staff notes.
2. Choose **Dismissed**, **Action taken** or **Issue a warning** and record the reason. Keep the reporter's name out of any warning. [Hiding a post](removals.md) or [restricting an account](sanctions.md) takes a separate action.
3. An eligible moderator who didn't issue the warning claims the appeal and explains why it's upheld or withdrawn. If you have only one eligible moderator, arrange a second reviewer before issuing warnings.

Use **Warn → Send warning** on a readable post for a direct warning. The recipient needs forum access. Local moderators can't warn an owner or peer. Each post can receive one direct warning per forum. Evidence access ends after 90 days.

Schedule `bin/rails reports:purge_evidence` daily in the board's environment.
