# Bring old SMF likes over as thanks

A [private move](private-moves.md) can keep eligible likes on published SMF 2.1 posts. RubyBoard calls these [thanks](../members/reading.md). You can turn them on in **Board settings**. They start off. A member can see the count and their own choice. Other members’ names are private.

Check `post_like` in the receipt. An old cached total alone can’t tell you who clicked like. The move needs the actual relationship, a mapped member and a published post. Hidden posts and reactions added by plugins stay out.

## Putting likes back into SMF

Prepare [protected history](protected-history.md) for a return to another forum. To install likes in the live tables of a stopped SMF 2.1 copy, choose `RESTORE_POST_LIKES=yes` for both the trial and approved write. Check visibility first. SMF can show the names that RubyBoard keeps private.

The old relationship must still refer to the same member and post. The write stops if an original relationship can’t be restored. If someone later removes a like in SMF, there’s no separate active copy to bring back on the next move.
