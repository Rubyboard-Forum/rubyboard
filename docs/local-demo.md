# I just want to see the forum

If you want to click around, post a reply and see how it looks, this is the one I’d use. You don’t need a domain, a mail server or a database set up.

On x86-64 Linux with glibc, get Ruby 3.3.14, Bundler 2.5.22, a C compiler, make and the libvips tools. From the extracted RubyBoard folder, run

```sh
bin/demo
```

It asks before downloading any missing gems. Open `http://127.0.0.1:3417/`. If something else is using that port, try `bin/demo --port 3418`.

## Where did the registration email go?

1. Click **Register**. Try `river@example.test`.
2. Open `/local-inbox` on the same address. Your sign-up link is there.
3. Pick a name and a throwaway password. Go to **Introductions → New topic**.

When you press **Ctrl+C** you lose the demo posts, accounts and photos. The gems stay installed.

Want to keep what you write? [Install your own board](first-board.md).
