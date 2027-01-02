# Install a plugin with its own code

If you’ve downloaded a JSON file and wondered where the rest of the plugin went, it’s already on the board. The file just tells [one of the built-in panels](plugin-authoring.md) what to do.

A code plugin brings its own Ruby, views and assets. It runs with the same access to the board as RubyBoard itself. Read it first. You need shell access to install it.

## Let people pick the answer

For a help forum, try **Solved**. It ships with the board. Add `solved` to `RUBYBOARD_ADDONS` alongside any existing names, then restart the board.

1. Open **Administration → Themes & plugins → Server add-ons**. Choose **Add to board** on Solved, then **Activate**.
2. Open **Choose forums**. Pick **Allow solutions** for your help forum.
3. Start a test question and have somebody reply. The person who asked or a moderator can choose **Mark as solution** below the reply. Click the link beside the title to jump back to it.

Switching solutions off in a forum hides its answers. Turning it back on brings them back. Hiding an answer, splitting it out or moving the topic to another forum clears the choice.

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
2. Restart those processes. In **Administration → Themes & plugins → Server add-ons**, choose **Add to board**.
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

## Put a button beside a reply

[The Solved plugin](../../addons/solved/addon.rb) shows how to do it without adding a panel to the index. Its [manifest](../../addons/solved/manifest.json) names the component and the audience. The actual work lives in the plugin.

Every slot gets `plugin`, the installed package. The other names below are locals in the partial.

| Slot | Where it appears | Locals |
| --- | --- | --- |
| `forum_settings` | Edit forum | `forum` |
| `forum_tools` | Above the topic list | `forum` |
| `topic_marker` | Beside each topic | `topic` |
| `topic_tools` | Beside the title | `topic` |
| `post_actions` | Below a reply | `post`, `topic`, `number` |
| `after_author` | Author details | `author` |
| `after_post` | Inside the message | `post` |
| `before_editor` | Above the editor | `forum`, `topic` |
| `footer` | End of a board page | |

Call `addon.prepare :topic_list` once for a page of `topics` or `addon.prepare :discussion` for one `topic` and its `posts`. Both blocks take `plugin:` and `member:` too. A guest has no member. The return value becomes `context` in the marker, topic tools or post actions. [See the batch lookup](../../addons/solved/models/solved/answers.rb).

For topic filters, register the allowed values with `addon.filter_topics`. Return a Topic relation or `nil` to leave the list alone. RubyBoard intersects the result with what the reader may see. [Solved’s filter](../../addons/solved/views/solved/_filter.html.erb) keeps the current prefix.

Use `addon.settings "/forums"` for a settings link. Define the matching route and check staff access in its controller.

## Run code after a change

Register a handler with `addon.on(:post_created)`. It runs after the transaction commits. Handlers receive the changed record and your active plugin. A handler can see private data regardless of who can see your panel.

- Posts also send `post_changed`, `post_hidden`, `post_restored` and `post_deleted`.
- Topics send `topic_created`, `topic_changed`, `topic_moved` and `topic_deleted`.
- A merge or split sends one `replies_moved` event. Read `source_id` and `destination_id`. Check `selected_ids` first for a hand-picked set. Otherwise `first_id` marks the start of a split. Both are empty on a merge.

Keep handlers short. An error is reported after the write. RubyBoard won’t roll back the reply or retry the handler. For a setting tied to a forum or a reference to one reply, see [AddonLink](../../app/models/addon_link.rb).

## Package the files

Use one folder with the slug as its name. For `first-replies`, the Ruby namespace folder is `first_replies`. Put Ruby files in `controllers` or `models`, templates in `views`, styles and pictures in `assets/first-replies` and translations in `locales/first_replies.en.yml`. You can include a `README.md`.

From the directory above the plugin, make a **new** file with `zip -X -r first-replies.zip first-replies`. Keep it under 16 MiB compressed, 24 MiB extracted, 8 MiB each and 256 entries. Use short ASCII paths. Leave out links, encryption and ZIP64.

## Replace a whole template

Have a look at `addons/harbour`. This is a server theme. Its views mirror the folders in `app/views`. Keep the access checks in any template you replace.

Harbour Master and Pinboard both ship in the source. Try them with `RUBYBOARD_ADDONS=harbour,pinboard`, restart the server and add them from the same **Server add-ons** list.
