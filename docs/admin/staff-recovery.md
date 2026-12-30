# Keep a way back into your owner account

On your first owner sign-in, scan the QR code with your authenticator app. If you enter the key manually, choose time-based codes, SHA-1, six digits and a 30-second period.

Confirm a fresh code and save the eight one-use recovery codes somewhere private and offline. Keep the setup key and QR code to yourself.

If the app gives you a code that fails, check the phone and server clocks and wait for the next one. If you lose the phone, use your password and one unused second-factor recovery code to sign in.

Use the separate [password recovery sheet](../members/account-lifecycle.md) for a forgotten password.

## Replace the authenticator with an operator

1. Verify the owner's identity independently. Restrict public access and check the hostname, account and data path before changing anything. Recovery needs trusted server access and the keys for this database.
2. On the intended installation, run `bin/board task security:recover_owner` in an interactive terminal in the server's environment. In local development, use `bin/rails security:recover_owner`. Confirm the owner and have them enter a fresh password twice at the prompt.
3. Keep the board restricted while the owner signs in, enrols a new authenticator and stores fresh codes. Check a fresh sign-in and that old sessions and codes fail. Log who did the recovery and when, keeping secrets out of the log.

A normal restore keeps the enrolled authenticator and invalidates its spare codes. Once you're signed in, open **Edit profile → Authenticator recovery codes**, enter your password and a fresh app code, then save the replacement sheet.
