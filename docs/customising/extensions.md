# Try a theme or put a panel on the board

Open **Administration → Themes & plugins** as an owner. Install something under **Included themes** or **Board features**, or choose **Upload a package** for a JSON file or a ZIP with theme artwork. An installed package starts inactive.

## Change the look

Try **Common Room** and choose **Preview**. Check an index, a forum and a topic at phone and desktop widths. In **Settings**, save any changes and choose **Preview saved theme** to see them.

**Activate** makes it the board default. Visitors and members using **Board default** get that theme.

**Offer to members** puts it in their profile theme selector. Saving an active or offered theme changes it for its readers right away. For a redesign, use **Edit an inactive copy**.

To go back, activate the old theme, or deactivate the current one to bring back Classic Blue. Use **Stop offering** to take it out of profile choices.

## Put up a panel

For [a plugin with its own pages and Ruby code](developer-addons.md) you’ll need shell access. The panels below are already on the server.

In the plugin's **Settings**, choose a heading, **Display on** and **Visible to**, then save and **Activate**. Check the actual page with a second browser profile. Start with a [club diary](club-plugins.md), a [photo strip](community-plugins.md) or a [personal draft shelf](personal-plugins.md).

**Live chat** is readable by active signed-in members, including people outside your private forums. Keep private discussions in their forums. Messages age out after 24 hours. Schedule `bin/board task chat:purge` daily for quiet rooms.

## Replace or take down a package

Use **Download package** first. Deactivate the package and stop offering it to members if applicable. Choose **Update from file → Review changes** with the same slug, type and plugin component. Confirm **Replace installed version** within 15 minutes. Check the inactive result before putting it back.

A theme update keeps your edited templates. Check **Edit templates** for a **Review** notice. If a [child theme](theme-studio.md#keep-a-couple-of-variations) is in use, deactivate it and stop offering it before updating the parent. Make children independent before removing the parent.

Removing a package deletes its settings, template history and artwork. Removing a chat room also deletes its messages. Deactivate the room if it just needs to close for a while.
