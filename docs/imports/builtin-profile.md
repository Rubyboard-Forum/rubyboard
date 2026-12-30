# What happens to old website and profile fields?

The [private move](private-moves.md) can keep stock profile text such as a website, personal note or location. Which fields come over depends on the old forum and its version.

- **SMF** includes personal text and the website title and address. SMF 2.0 also stores location here. On 2.1, check [custom profile fields](smf-profile.md).
- **MyBB** can bring the stock website field.
- **phpBB 3.0** can bring location, website, occupation and interests. For 3.1 through 3.3, those are [stock custom fields](phpbb-profile.md).

RubyBoard encrypts the original words. Stock field text stays off profile pages and out of personal downloads, even after a claim. A free-text field can contain sensitive details, so keep the transfer and backup private. Account closure removes the saved entry.

Prepare [protected history](protected-history.md) on a PHP destination if you want the fields to come back. They stay in that archive when you enable custom field restoration.

A new value, changed field definition or different account on the destination can supersede an earlier copy. Check `profile_value` in the content comparison and review omissions against the old backup.
