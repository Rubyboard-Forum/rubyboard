# Carry the original smiley choice back

Set `RESTORE_POST_SMILEYS=yes` on the stopped destination for both the test import and the approved write. It applies to newly moved, verified published posts. Read the `post_render` warnings and open an example with smileys allowed and another with them off.

- **phpBB** can enable the setting when the post has both BBCode and automatic links off. It saves the choice for the next edit. The already stored post text stays as it was.
- **SMF** can show smileys when it displays the post. The site's settings and the member's chosen smiley set still apply.
- **MyBB** stores the switch the other way round. Enabling requires an ordinary forum with smileys allowed and HTML and MyCode off.

The transfer keeps recognised parser details privately where supported. RubyBoard uses [the saved display choices](post-render-options.md) to show imported posts. A PHP write leaves post text, board settings and the other original parser fields alone.
