# Compare who could read the old board

In **Administration → Import & export**, open the import audit and choose **Compare with** the original software. This works after a private import from phpBB 3.x, MyBB 1.8 or SMF 2.x.

The summary on the import page compares guest access to forum names and discussions. A forum can have both a known change and an unknown permission. If the original details are incomplete, the page says so.

Start with the member box empty to compare as a guest. Choose **More access here** first. Then open **Review** for uncertain, held and different results. A question mark means the source details can’t settle it. Check the stopped original.

Next try a local account name or its original number, such as `#42`. The number belongs to this import. A dash in current access means that person can’t sign in. Use the explanation to find parent restrictions and group grants before editing the destination.

Check **View**, **Read**, creating a topic, replying and editing your own post. Test staff roles, approval queues, locks, plugin rules and ban exceptions separately in the actual forums.

## Check every imported reader

On the stopped RubyBoard copy keep the original private package and its separate history key. Use a new report file with an owner-only parent outside both the web root and package.

```sh
mkdir -m 700 /private/reader-review
OFFLINE_COPY=yes SOURCE=club-old DIRECTORY=/private/club-old \
  FILE=/private/reader-review/before.jsonl bin/board task board:compare_readers
```

On a development clone use `bin/rails board:compare_readers` with the same variables. The report has one line per reader and mapped forum, including the guest. Keep the IDs and policy decisions private.

The totals separate guest and member changes.

- `wider_guest_forums` counts forums where guests gained a right.
- `members_with_wider_access` counts each imported member once, even across several forums.
- `uncertain_readers` includes the guest or any imported member with an unknown original permission.
- `disabled` counts readers who can’t sign in. Check them again after a claim.

The command checks the package against the receipt and stops on conflicting IDs or missing mappings. A successful run only means the comparison finished. Resolve wider and unknown permissions, run it again after your changes and check actual links with fresh sessions.
