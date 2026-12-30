# Keep plain text, BBCode and Markdown straight

A post containing `[b]example[/b]` might be teaching BBCode, or the writer might want **example** in bold. Open one of each on your test copy. Add a Markdown link, a quote and an inline photo while you're at it.

Use the [private move](private-moves.md) and set up [protected history](protected-history.md) on the stopped destination. The old forum gets a text version governed by its own editor.

The saved RubyBoard format can come back with the post if its identity, stored text and supported parser settings still match.

A first import recognises some common BBCode and treats other text as plain text. Check custom tags by hand. RubyBoard can't tell that somebody meant Markdown just from the punctuation. See [what happens to links and smileys](post-render-options.md) for per-post settings.

On the return read, use the same history key. Review format warnings for edits, missing posts or conflicting records. Check `post_format` and `post_render` in the [content comparison](private-moves.md#compare-the-two-copies), then open the sample posts as a member on both boards.
