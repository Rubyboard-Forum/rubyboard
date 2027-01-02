# Put a picture between two paragraphs

Place your cursor between two paragraphs and [add a photo](post-images.md). In **Visual** you’ll see it right in the message.

Wrong spot? Click where you want the photo, then choose **Insert here** beside its description. Use the up and down arrows to move it a paragraph at a time. This also works when editing a published post.

**Below text** puts the photo back under your message. **Remove** deletes it from the draft. You can [remove a published photo](post-images.md) on the post itself.

## Working in Source

Each picture has a marker, like `{{photo:42}}`. Put it on a line of its own in Markdown, BBCode or Plain text. Use **Preview** to check where it lands.

Each photo displays once. A marker inside a quote or code sample stays as text. Use the marker shown in the current editor. Its number can change when you publish.

## Check photos after a move

Use a [private move](../imports/private-moves.md) with the actual media directory. Pick a thread where the picture needs to land between two steps. Compare the paragraphs, the picture and who can open its URL on both boards.

Check the `inline_photo` entries on the receipt if a photo lands below the post or shows a marker instead.

Older board versions and custom attachment tags can lose placement. For a return through SMF without native inline photos, keep the [protected history table and its key](../imports/protected-history.md) separately. A changed post or replaced file needs a fresh manual check before restoring placement.
