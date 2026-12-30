# Working on RubyBoard

If something’s broken, [open an issue](https://github.com/Rubyboard-Forum/rubyboard/issues). Tell me how to get there and what you expected to happen. A screenshot helps with layout problems. [Security reports go here](SECURITY.md).

For a bigger change, I’d rather talk it through before you spend a weekend on it.

## Running it locally

Use Ruby 3.3.14 and Bundler 2.5.22 on x86-64 Linux. You’ll need a C compiler, make and the libvips tools.

```sh
bin/setup
bin/dev
```

Keep the change small enough to review. If you’ve fixed a bug, include a test that would have caught it. Run the relevant tests and `bin/check` before opening a pull request.

For changes to permissions, try the same action as a guest and as a member who shouldn’t have access. Please use made-up posts and accounts. Keep real forum data, secrets and deployment files out of commits.
