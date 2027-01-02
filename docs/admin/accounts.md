# Let members sign up at a pace you can manage

For a club opening to a few people, I'd start in **Administration → Registration** with **No email · Admin approval**. Applicants choose a name and password.

Under **Question for admin approval**, you can ask one simple thing, like which part of the hobby brought them here. Keep the question to 160 characters and leave personal details out of it.

Open the registration queue to approve or decline requests. Only an owner who has completed two-step sign-in can review them. Pending accounts have no public profile or signed-in access. Changing the registration mode leaves the queue waiting for your decisions.

Use **Daily signup limit** if you want to open in batches. It resets at midnight UTC. Pending accounts and accepted invitations use a slot. Asking for an email link doesn't use one. Set the limit to `0` to leave it open.

When the board uses email registration, the applicant follows the link sent to the submitted address to choose a name and password. Use the local development inbox with fictional data on a trusted machine. [Check outgoing mail](../server/operator.md#outgoing-mail) before relying on real addresses.

## Hand out invitations in person

Having a club night? Choose **Invitation code · Admin approval** or **Invitation code · Activate immediately** and save. Open **Print or revoke invitation codes**, pick how many you need and choose when they expire. Keep a copy of the sheet if you need it later. The forum only shows the codes once.

The guest opens the registration address on the ticket, enters the code and chooses a name and password. Each ticket works once. Nobody needs an email address. Encourage members to keep their password recovery codes somewhere safe.

You can revoke a lost ticket by number. Changing registration modes cancels unused codes. Each successful signup counts towards the daily limit, including one waiting for approval.

## Give the club its own profile fields

Open **Administration → Profile fields**. Add “Current build” or “Favourite album”. New fields start as members only. You can let members share a particular field with guests too.

One field at a time can appear beside posts. Each member still has to opt in on their own profile. Switching the field clears earlier opt-ins. Visitors can only see answers their authors chose to make public.

Deleting a field removes its answers too. Any profile data saved during a move stays separate and private.

## Help with a sign-in problem

Member names are also sign-in names. Use 2–24 ASCII letters, numbers, underscores, dots or dashes, with a letter or number first. Passwords need at least 12 characters and fit within 72 bytes.

A member can change their own password using the current one and cancel sessions under **Devices**. For a forgotten password, point them to [recovery](../members/account-lifecycle.md). Staff accounts still need a working second factor. Only a trusted operator can grant ownership or [recover an owner account](staff-recovery.md).
