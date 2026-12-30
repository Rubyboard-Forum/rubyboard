# Give members a reason they can actually pick

A swap forum might want **Duplicate listing**. In **Administration → Report reasons**, choose **Add a reason**. Use a short plain-text label up to 100 characters. The same label appears in every language.

Set the display order from 0 to 65,535. Lower numbers go first, and ties go in the order you added them. If you ask for details, members need at least three characters after trimming, up to 2,000 total. The standard **Other** option also needs details.

Tick **Show this reason on the report form** when you're ready. **Edit** changes the choice and **Disable** takes it off the form. Existing case records keep the wording the member saw when filing.

## Keep a choice from another forum

For phpBB or MyBB, choose **Report reasons** on the incoming [private move](private-moves.md) checklist or set `PRESERVE_REASONS=yes` before the read. Check the `reason_records` count. The package can include unused choices and long descriptions.

Open **Administration → Report reasons → Imported report reasons**. Owners can check the original wording, scope and description. A MyBB choice needs a recognised scope covering posts before it can become a local post reason.

Check the wording and choose **Add to board**. Each imported entry gets one local copy, with activation up to you. A return move keeps the catalog in [protected history](protected-history.md). Set up any live choices separately in the destination's admin panel.
