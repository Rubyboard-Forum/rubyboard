# Keep old bookmarks and quote links working

After a [private import](private-moves.md), set the server’s `RUBYBOARD_LEGACY_SOURCE` to the old engine and the source name you used. For a MyBB board called `club` use `RUBYBOARD_LEGACY_SOURCE=mybb:club`. The other prefixes are `phpbb` and `smf`. Restart Rails.

Forward the old paths and their original query strings to RubyBoard. Strip the old directory prefix in the proxy if the forum lived under one. Only one import can own the old root paths. Links like `/imported/club/post/87` work independently for each source.

| Old site | Addresses to try |
| --- | --- |
| phpBB | `/viewforum.php?f=5`, `/viewtopic.php?t=23&p=87`, `/download/file.php?id=9` |
| MyBB | `/forumdisplay.php?fid=5`, `/showthread.php?tid=23&pid=87`, `/thread-23-post-87.html`, `/attachment.php?aid=9` |
| SMF | `/index.php?board=5.0`, `/index.php?topic=23.msg87#msg87`, `/index.php?action=dlattach;topic=23.0;attach=9` |

Exact post links follow the post after splits or merges. MyBB page numbers can carry over. phpBB and SMF page offsets start at the beginning, since page sizes may differ. A fragment by itself never reaches the server.

Keep the temporary redirects out of shared caches. Try a public link and a restricted one as a guest and member. Hidden posts, held files, missing IDs and unsupported custom SEO or PM links don’t redirect.

## Quoted replies

A moved quote can link the author’s name to the original post if the source stored a verified reference and the reader can still open it. Check the `quote_ref` count and try one guest and one member. The quotation text itself remains visible wherever it was published, so check it before opening a forum.

Stock phpBB 3.0 and 3.1 quote names without post IDs. Those quotes stay as text. Use [protected history](protected-history.md) to keep verified links through a PHP return.

## After another move

Give the new import a fresh `SOURCE`, then open **Check earlier addresses** in the import review. Test a forum, topic and post as an owner and as a guest. An existing namespace wins over a conflicting imported one. Earlier forum, topic and post aliases can travel again. File aliases don’t travel through a second move.

## Global announcements

A phpBB topic from forum zero can land in **Global announcements** for review. A board-wide pin still needs access to its home forum. On a PHP return it becomes a forum sticky, with the original scope kept only in protected history.
