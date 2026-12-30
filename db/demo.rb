return unless Rails.env.development? || Rails.env.test?
raise "Use a fresh board for sample discussions." if Member.exists? || Topic.exists?
Rails.application.load_seed

ApplicationRecord.transaction do
  people = [
    ["Robin", "fox", "RubyBoard maintainer"],
    ["Maki", "brown", "Running a tiny server under the stairs."],
    ["sakura", "gold", "Tokyo · Film photography"],
    ["takahiro", "blue", "Ruby, keyboards and long bike rides."],
    ["elise", "red", "Still using my 2008 ThinkPad."],
    ["kenta", "green", "One more test before bed."],
    ["neko", "fox", "Listening to records."],
    ["hoshi", "blue", "New here."]
  ].map.with_index do |(name, avatar, signature), i|
    Member.create!(name: name, avatar: avatar, signature: signature, created_at: (80 - i * 10).days.ago)
  end

  board = [
    ["Announcements", [
      ["Board rules", 0, "Keep replies on topic. Ask before sharing someone else’s work. If you have a problem with another member, contact a moderator."],
      ["Welcome to RubyBoard!", 1, "The doors are open. Tell us where you’re posting from in Introductions and show us what you’ve built in Showcase."]]],
    ["Introductions", [
      ["A hello from Porto", 4, "I spent the weekend building a shelf for the old consoles. Anyone else here collect handhelds?"],
      ["Hello from Tokyo!", 2, "I found this board while looking for somewhere to share photos from my neighbourhood. I develop my film in a tiny bathroom."]]],
    ["General Discussion", [
      ["What was your first forum?", 0, "Mine was a board about building computers. I can still remember the exact sound my modem made."],
      ["How do you keep old links alive?", 1, "I’m moving a club website. Some of the links in the newsletter go back to 2002. How have you handled redirects?"],
      ["What are you working on?", 3, "I’ve spent the last two weekends wiring up a little e-paper display for the hallway. It shows the next three trains and whether I need a coat.\n\nWhat’s on your workbench this week?"]]],
    ["Showcase", [
      ["A tiny darkroom timer", 2, "I finally made a timer with a red display that I can read without fogging paper."],
      ["My first Rails app: TaskBoard", 4, "The index cards kept falling off my fridge. I built a shared task list instead. It runs on an old laptop in the kitchen."]]],
    ["Help & Support", [
      ["Getting started on Linux", 5, "What do you use to switch Ruby versions between projects?"],
      ["Routing question (resources vs. map)", 5, "I’m following an old tutorial that uses map.resources. Is resources :photos the current equivalent?"]]],
    ["Off Topic", [
      ["Your favourite local record shop", 4, "There’s a shop near me with a listening booth and an incredible jazz section. I go every Saturday."],
      ["What are you listening to?", 6, "A friend lent me a copy of In Rainbows. I’ve had it on repeat all morning. What record would you lend a friend?"]]]
  ]

  board.each_with_index do |(name, threads), i|
    forum = Forum.find_by!(name: name)
    threads.each_with_index do |(title, author, text), j|
      topic = forum.topics.create!(title: title, pinned: j.zero?)
      replies = [[author, text]]
      if title == "What are you working on?"
        replies += [
          [2, "I’m scanning the negatives my grandfather left me. I found a shot of my street before the train station was built."],
          [0, "A new home for our old message board. I spent most of last night getting the little folder icons right."],
          [4, "The kitchen task board finally has a print view. My flatmate still prefers paper."],
          [3, "If you post a photo of that setup in Showcase I’d love to see how you mounted the screen."]
        ]
      end
      last = (threads.size - j - 1).days.ago - (i + 1).hours
      replies.each_with_index do |(person, body), k|
        topic.posts.create!(member: people[person], body: body, created_at: last - (replies.size - k - 1).minutes)
      end
      topic.update_columns(updated_at: last, locked: i.zero? && j.zero?)
      people.first.mark_read(topic, topic.posts.last.id) if [1, 4].include?(i)
    end
  end
end
