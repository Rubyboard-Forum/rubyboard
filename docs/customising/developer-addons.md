# Install a plugin with its own code

If you’ve downloaded a JSON file and wondered where the rest of the plugin went, it’s already on the board. The file just tells [one of the built-in panels](plugin-authoring.md) what to do.

A code plugin brings its own Ruby, views and assets. It runs with the same access to the board as RubyBoard itself. Read it first. You need shell access to install it.

## Try First Replies

Download **First Replies** from [Plugins](https://rubyboard.com/plugins.html). Put the ZIP outside the web root. In the RubyBoard folder, with the bundle installed, run

```sh
bin/plugin inspect /tmp/first-replies.zip
```

Check the list of files, inspect the source and compare the checksum with the one on the download page. A matching checksum identifies the file. It doesn’t tell you the code is safe.

Replace `CHECKSUM` below with the 64 characters you checked.

```sh
bin/plugin install /tmp/first-replies.zip --sha256 CHECKSUM
```

The installer puts the files in `addons/first-replies`. It won’t overwrite a plugin. It hasn’t started one either.

1. Add `first-replies` to `RUBYBOARD_ADDONS` on each process that runs the board. Use commas to keep other names, for example `pinboard,first-replies`.
2. Restart those processes. In **Administration → Themes & plugins → Available on this server**, choose **Add to board**.
3. Open **Settings**, choose where you want it, then **Activate**. Start a topic with a new test account. Reply to it and watch it drop off the list.

With Docker, install into the source folder before building. Add `!addons/first-replies/**` at the end of `.dockerignore` and rebuild the image. Set `RUBYBOARD_ADDONS` when you recreate the containers. Keep a copy of the ZIP outside your board for upgrades.

To take a plugin off the page, deactivate it. To stop loading the code, remove its name from the environment and restart every process.

## Make your own

[Pinboard](../../addons/pinboard/addon.rb) is a small working example. It puts a list on the index, adds a link above the topics and has its own page under `/addons/pinboard`.

```ruby
Rubyboard::Addons.register("pinboard") do |addon|
  addon.panel "pinboard/panel", locations: %w[before_forums after_forums], lines: 1..12
  addon.slot :forum_tools, "pinboard/forum_link"
  addon.routes do |routes|
    routes.get "/", to: "pinboard/topics#index", as: :topics
  end
end
```

Copy `addons/pinboard` under a new name. Change the slug in the [manifest](../../addons/pinboard/manifest.json), the registration and the asset paths. Rename the Ruby modules and view folders to match. Zip the named folder including `addon.rb` and `manifest.json`, then try `bin/plugin inspect`.

Use the board’s visibility scopes. Check the URL as a guest, as a member with access and as somebody who can’t see a private post. A link you’ve hidden can still be typed in. Protect writes against forged requests and check permissions on each request. Post callbacks can receive private posts too.

## Package the files

Use one folder with the slug as its name. For `first-replies`, the Ruby namespace folder is `first_replies`. Put Ruby files in `controllers` or `models`, templates in `views`, styles and pictures in `assets/first-replies` and translations in `locales/first_replies.en.yml`. You can include a `README.md`.

From the directory above the plugin, make a **new** file with `zip -X -r first-replies.zip first-replies`. Keep it under 16 MiB compressed, 24 MiB extracted, 8 MiB each and 256 entries. Use short ASCII paths. Leave out links, encryption and ZIP64.

## Replace a whole template

Have a look at `addons/harbour`. This is a server theme. Its views mirror the folders in `app/views`. Keep the access checks in any template you replace.

Harbour Master and Pinboard both ship in the source. Try them with `RUBYBOARD_ADDONS=harbour,pinboard`, restart the server and add them from the same **Available on this server** list.
