# Let members sign up at a pace you can manage

For a club opening to a few people, I'd start in **Administration → Registration** with **No email · Admin approval**. Applicants choose a name and password.

Under **Question for admin approval**, you can ask one simple thing, like which part of the hobby brought them here. Keep the question to 160 characters and leave personal details out of it.

Open the registration queue to approve or decline requests. Only an owner who has completed two-step sign-in can review them. Pending accounts have no public profile or signed-in access. Changing the registration mode leaves the queue waiting for your decisions.

Use **Daily signup limit** if you want to open in batches. It resets at midnight UTC. Pending accounts and accepted invitations use a slot. Asking for an email link doesn't use one. Set the limit to `0` to leave it open.

When the board uses email registration, the applicant follows the link sent to the submitted address to choose a name and password. Use the local development inbox with fictional data on a trusted machine. [Check outgoing mail](../server/operator.md#outgoing-mail) before relying on real addresses.

## Help with a sign-in problem

Member names are also sign-in names. Use 2–24 ASCII letters, numbers, underscores, dots or dashes, with a letter or number first. Passwords need at least 12 characters and fit within 72 bytes.

A member can change their own password using the current one and cancel sessions under **Devices**. For a forgotten password, point them to [recovery](../members/account-lifecycle.md). Staff accounts still need a working second factor. Only a trusted operator can grant ownership or [recover an owner account](staff-recovery.md).
