# Set up a built-in panel

A JSON file saves settings. To install or write a plugin with its own code, see [server plugins](developer-addons.md).

For a guest welcome, save this as `welcome.json`, then open **Administration → Themes & plugins → Upload a package**. Check its **Settings** and activate it. Open a forum in a signed-out window. The notice goes above the topic list. When you sign in, it disappears.

```json
{
  "api": 2,
  "kind": "plugin",
  "slug": "harbour-welcome",
  "name": "Harbour welcome",
  "version": "1.0.0",
  "options": {
    "component": "notice",
    "hook": "forum_header",
    "audience": "guests",
    "heading": "Visiting for the first time?",
    "text": "You can read along as a guest. Join the club to ask a question or share a photograph."
  }
}
```

Use UTF-8 JSON up to 16 KiB. Choose a unique slug of 2–40 lowercase ASCII letters, digits or hyphens starting with a letter.

Keep headings and messages to plain text. A heading fits 1–60 characters and a message up to 300. Keep the `text` key even if a component allows an empty message.

## Change the audience or the spot on the page

Use `everyone`, `guests` or `members` for the audience. That controls the panel itself. Forum access still follows the board's permissions. Use `before_forums` or `after_forums` for the index, `forum_header` above a forum's topics or `after_topic` below a discussion. Check which spots your [component accepts](#choose-a-component).

For a change to an existing package, keep its slug, type and component and use [Update from file](extensions.md#replace-or-take-down-a-package). For a separate copy, give it a new slug. When sharing a package, read the saved headings and messages first. A download contains the local settings.

## Choose a component

| Component | Positions | Audience | `lines` |
| --- | --- | --- | --- |
| `notice` | All | Any | Omit |
| `recent` | All | Any | 1–12 |
| `unanswered` | All | Any | 1–12 |
| `chat` | Index only | `members` | 5–50 |
| `poll_booth` | All | Any | 1–8 |
| `members_picks`, `photo_strip`, `on_this_day` | All | Any | 1–12 |
| `club_diary` | Index only | Any | Omit |
| `webring`, `club_faq` | All | Any | Omit |
| `watch_desk`, `draft_shelf`, `search_book`, `last_visit` | Index only | `members` | 1–12 |

The [club panels](club-plugins.md) require an `entries` array of up to five objects. You can install an empty list and fill it in from Settings before activation. Each object has the following fields.

| Component | Required | Optional |
| --- | --- | --- |
| `club_diary` | `title` (80), `date` (YYYY-MM-DD) | `place` (100), `note` (200) |
| `webring` | `name` (80), `url` (HTTPS domain, 500) | `description` (200) |
| `club_faq` | `question` (120), `answer` (400) | None |

Lengths are in characters. Keep `lines` an integer where the component needs it. See [the club panels](club-plugins.md) for examples.

## A link for club members

If you maintain a fork, you can register another panel in the app. For a plugin you can hand to someone else, [package your code](developer-addons.md#package-the-files).

On a development board, put this in `config/initializers/club_links.rb`.

```ruby
Rails.application.config.to_prepare do
  BoardPlugin.register "club_links",
    partial: "boards/club_links",
    locations: %w[before_forums after_forums],
    audiences: %w[members]
end
```

Create `app/views/boards/_club_links.html.erb`.

```erb
<p class="pad">
  <%= link_to t("navigation.members"), members_path %>
</p>
```

Restart the server. Save this as `club-links.json`, then install and activate it.

```json
{
  "api": 2,
  "kind": "plugin",
  "slug": "club-directory",
  "name": "Club directory",
  "version": "1.0.0",
  "options": {
    "component": "club_links",
    "hook": "after_forums",
    "audience": "members",
    "heading": "Club directory",
    "text": "Find a member by name."
  }
}
```

Sign in and follow the link below the forum list. Sign out and the panel disappears. The JSON won’t install on a board that doesn’t have `club_links` registered.
