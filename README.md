# RubyBoard

I missed the sort of forums where you’d come back a few years later and the same people would still be there, arguing in the same thread. So I started working on one. :)

RubyBoard is a self-hosted forum written in Ruby on Rails. You can run it without email, make a section just for your club and give everyone a copy of their own posts and photos.

[![RubyBoard showing the forum list and the last person to post in each forum](docs/images/rubyboard.png)](https://rubyboard.com/themes.html)

## Have a look

On x86-64 Linux with glibc, Ruby 3.3.14, Bundler 2.5.22, a compiler, make and the libvips tools, run this from the project directory.

```sh
bin/demo
```

Open [127.0.0.1:3417](http://127.0.0.1:3417/). The demo comes with a few discussions and its own [inbox](http://127.0.0.1:3417/local-inbox). It starts fresh every time.

## Install it

[Docker Compose](docs/container.md) · [Linux](docs/first-board.md) · [Kamal](docs/kamal.md)

PostgreSQL is the default. SQLite works too.

**First public beta.** Before you invite everyone, [try the board as a regular member](docs/server/launch.md). If you’re bringing an old forum over, [work on a copy](docs/server/upgrade.md) and keep the original around.

[Handbook](https://rubyboard.com/docs/) · [Themes](https://rubyboard.com/themes.html) · [Plugins](https://rubyboard.com/plugins.html) · [Community](https://community.rubyboard.com/) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT licence](LICENSE)
