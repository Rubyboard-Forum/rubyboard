module BoardExports
  # The only principal for this format is a guest, even when the operator
  # running the command is the board owner.
  class Archive < Writer
    private

    def write_contents
      @counts = { forums: 0, topics: 0, posts: 0, photos: 0 }
      write("reader.css") { |file| file.write(File.binread(File.join(__dir__, "reader.css"))) }
      forums = Forum.visible_to(nil)
      page("index.html", @board.name) do |out|
        out.puts "<p>Public archive · #{h(@snapshot.first(10))} UTC</p>"
        Category.where(id: forums.select(:category_id)).in_board_order.each do |category|
          out.puts "<section><h2>#{h(category.name)}</h2>"
          forums.where(category_id: category.id).in_board_order.each do |forum|
            out.puts %(<p><a href="forum-#{forum.id}.html">#{h(forum.name)}</a><br>#{h(forum.description)}</p>)
            forum_page(forum)
          end
          out.puts "</section>"
        end
        out.puts "<p>No public forums.</p>" if @counts[:forums].zero?
      end
    end

    def forum_page(forum)
      @counts[:forums] += 1
      page("forum-#{forum.id}.html", forum.name) do |out|
        topics = Topic.visible_to(nil).where(forum: forum, id: Post.select(:topic_id))
        out.puts "<p>No public discussions.</p>" unless topics.exists?
        topics.find_each do |topic|
          out.puts %(<p><a href="topic-#{topic.id}.html">#{h(topic.title)}</a></p>)
          topic_page(forum, topic)
        end
      end
    end

    def topic_page(forum, topic)
      @counts[:topics] += 1
      page("topic-#{topic.id}.html", topic.title) do |out|
        out.puts %(<p><a href="forum-#{forum.id}.html">#{h(forum.name)}</a></p>)
        poll_results(out, topic)
        Post.visible_to(nil).where(topic: topic).preload(:member).find_in_batches(batch_size: 100) do |posts|
          images = PostImage.for_page(posts)
          posts.each do |post|
            @counts[:posts] += 1
            date = post.created_at.utc.strftime("%d %b %Y · %H:%M UTC")
            anchor = "post-#{post.id}"
            out.puts %(<article id="#{anchor}"><h2>#{h(post.member.name)} · #{date} <a href="##{anchor}">##{post.id}</a></h2>)
            if post.subject.present? && post.subject.strip != topic.title.strip
              out.puts %(<h3 dir="auto">#{h(post.subject)}</h3>)
            end
            out.puts %(<div class="message">#{body(post)}</div>)
            images.fetch(post.id, []).each do |image|
              bytes = PostImage.where(id: image.id, post_id: post.id).pick(:jpeg)
              name = jpeg("image-#{image.id}.jpg", bytes)
              out.puts %(<a href="#{name}"><img loading="lazy" src="#{name}" alt="#{h(image.alt_text)}"></a>)
              @counts[:photos] += 1
            end
            out.puts "</article>"
          end
        end
      end
    end

    def poll_results(out, topic)
      poll = Poll.find_by(topic: topic)
      return unless poll
      votes = poll.results
      out.puts "<section><h2>#{h(poll.question)}</h2><ol>"
      poll.options.each.with_index(1) do |label, choice|
        out.puts "<li>#{h(label)} (#{votes.fetch(choice, 0)})</li>"
      end
      out.puts "</ol></section>"
    end

    # Inert text preserves the addresses people shared. Navigation and
    # images must resolve from disk without scripts or third-party requests.
    def body(post)
      fragment = Nokogiri::HTML5.fragment(PostMarkup.render(post.body, post.markup).to_s)
      fragment.css(".smiley").each { |node| node.content = node["title"].to_s }
      fragment.css("a").each do |node|
        label = [node.text, node["href"]].compact.uniq.join(" · ")
        node.replace(Nokogiri::XML::Text.new(label, fragment.document))
      end
      fragment.to_html
    end

    def h(value) = ERB::Util.html_escape(value.to_s)

    def page(name, title)
      write(name) do |out|
        out.puts <<~HTML
          <!doctype html>
          <html lang="en"><head><meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'self'; img-src 'self'; base-uri 'none'; form-action 'none'">
          <title>#{h(title)} · Public archive</title><link rel="stylesheet" href="reader.css"></head>
          <body><header><a href="index.html">#{h(@board.name)}</a> · Public archive</header>
          <main><h1>#{h(title)}</h1>
        HTML
        yield out
        out.puts %(</main><footer><a href="index.html">Board index</a> · Saved #{@snapshot.first(10)} UTC</footer></body></html>)
      end
    end
  end
end
