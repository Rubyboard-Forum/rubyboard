# Save the old phpBB contact page wording

Choose **Contact page notice** in the incoming move guide, or set `PRESERVE_NOTICES=yes` for a [private read](private-moves.md) of your stopped copy. This works with phpBB 3.1 through 3.3. phpBB 3.0 has no stock contact notice to save.

In RubyBoard open **Administration → Import & export**, select the import and choose **Contact page notices**. You can check the old form setting and preview the copy.

Open **Original formatting** or use **Download original text** if you need the exact wording. Treat the download as private.

## Put the wording back later

On a stopped phpBB copy, disable the contact form before trying the [return](private-moves.md#from-rubyboard-to-a-php-board). In the outgoing guide choose **Contact page notice** and select the saved copy. Use the matching phpBB version and stock transactional configuration tables.

The trial can fill a blank notice or confirm an exact match. An edited notice, a partial match or an enabled form stops the restore. For a command-line trial use the selected catalog ID.

```sh
export NOTICE_CATALOG=replace_with_catalog_id
RESTORE_NOTICES=yes bin/forum-move write phpbb33 "$DIRECTORY"
```

Use the same options for the approved write.

```sh
RESTORE_NOTICES=yes APPLY=reviewed_digest bin/forum-move write phpbb33 "$DIRECTORY"
bin/forum-move check-history phpbb33 "$HISTORY_KEY_FILE"
unset NOTICE_CATALOG
```

Then preview the wording in phpBB. Give old links and custom BBCode a look before enabling the form yourself. The restore keeps it disabled and leaves recipients and mail settings alone.
