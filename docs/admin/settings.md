# Change the board's name, page size or opening hours

Open **Administration → Board settings** as an owner. Set the board name, tagline, guest time zone and how many topics or posts go on a page.

Choose **Save settings**. Page sizes can be 1–100. I’d leave the defaults of 30 topics and 10 posts unless your readers ask for something different.

Use **Announcement** for a short public notice on the index, and set a monitored **Independent abuse contact**. Guests can see both. After a private move, [compare imported settings](../imports/moving-settings.md) before applying them.

## Give people a maintenance window

Under **Scheduled maintenance**, enter the start and end in UTC and save. Check the UTC clock below the fields. Clear both dates and save to cancel.

During the window, readers can sign in, browse, save drafts and report problems. New posting, registration, votes, uploads, chat and messages wait.

**Emergency read-only mode** takes priority and stays on until you clear it. For a database move or upgrade, [stop the app and scheduled jobs](../server/operator.md) as well.

## Let public topics show up in search engines

On an installed production board, check guest access first, especially direct links to private discussions. Then turn on **Let search engines index public discussions**, save and check **Public sitemap**.

Use [forum permissions](permissions.md) to protect private content. Turning indexing off withdraws the sitemap while search engines may still hold earlier copies.

## Give members a title

In **Ranks**, enter a title and choose **Create rank**. Set a unique **Minimum posts** for an automatic title. Its count follows what the reader can see.

Leave the field blank for a special rank, then use **Assign rank** with an active member's name. **Manage** lets you find and remove an assignment. A rank is a public title. Use groups for access.
