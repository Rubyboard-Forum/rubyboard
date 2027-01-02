require "cgi"
require "tempfile"

class PersonalArchive
  # The plain text writer and these pages get the same authorised records.
  # Only the headings and filenames we generate become markup. Member text
  # stays literal, even if it originally contained a link or an embed.
  class ReadingCopy
    PAGE_BYTES = 1.megabyte
    PAGE_ENTRIES = 100

    def initialize(locale:, board:, name:)
      @locale = locale
      @board = board
      @name = name
      @pages = [0]
      @groups = {}
      @file = Tempfile.create("rubyboard-reader", binmode: true)
      File.unlink(@file.path)
      @entries = 0
    end

    def add(group, time, title, body, photos: [])
      article = <<~HTML
        <article>
          <h3 dir="auto">#{escape(title)}</h3>
          <time datetime="#{time.utc.iso8601}">#{time.utc.strftime("%Y-%m-%d · %H:%M UTC")}</time>
          <div class="text" dir="auto">#{escape(body)}</div>
          #{photos.map { |photo| image(photo) }.join}
        </article>
      HTML

      if @entries.positive? && (@entries >= PAGE_ENTRIES || @file.pos - @pages.last + article.bytesize > PAGE_BYTES)
        @pages << @file.pos
        @entries = 0
        @last_group = nil
      end
      if @last_group != group
        @groups[group] ||= @pages.size
        @file.puts %(<h2 id="#{group}">#{label(group)}</h2>)
        @last_group = group
      end
      @file.write(article)
      @entries += 1
    end

    def write_to(zip)
      size = @file.pos
      @file.rewind
      @pages.each_with_index do |offset, index|
        page = index + 1
        zip.put_next_entry(filename(page))
        zip.write(header(page))
        zip.write("<p>#{label(:empty)}</p>") if @groups.empty?
        IO.copy_stream(@file, zip, @pages.fetch(page, size) - offset)
        zip.write(%(</main>#{pagination(page)}<footer><a href="#top">#{label(:top)}</a></footer></body></html>))
      end
    end

    def close
      @file.close
    end

    private

    def escape(value) = CGI.escapeHTML(value.to_s)
    def label(key, **params) = escape(I18n.t!("reading_copy.#{key}", locale: @locale, **params))
    def filename(page) = page == 1 ? "index.html" : "writing-#{page}.html"

    def image(photo)
      directory = photo.is_a?(DraftPhoto) ? "draft-photos" : "photos"
      file = "#{directory}/#{Integer(photo.id)}.jpg"
      description = escape(photo.alt_text)
      %(<figure><a href="#{file}"><img loading="lazy" src="#{file}" alt="#{description}"></a><figcaption dir="auto">#{description}</figcaption></figure>)
    end

    def pagination(page)
      return "" if @pages.one?

      links = []
      links << %(<a href="#{filename(page - 1)}" rel="prev">#{label(:previous)}</a>) if page > 1
      links << label(:page, number: page, total: @pages.size)
      links << %(<a href="#{filename(page + 1)}" rel="next">#{label(:next)}</a>) if page < @pages.size
      %(<nav>#{links.join(" · ")}</nav>)
    end

    def header(page)
      links = @groups.map do |group, first|
        %(<a href="#{filename(first)}##{group}">#{label(group)}</a>)
      end
      nav = %(<nav>#{links.join(" · ")}</nav>) unless links.empty?
      <<~HTML
        <!doctype html>
        <html lang="#{escape(@locale)}">
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; base-uri 'none'; form-action 'none'; img-src 'self' file:; style-src 'unsafe-inline'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="robots" content="noindex,nofollow">
        <meta name="referrer" content="no-referrer">
        <title>#{label(:title)} · #{escape(@board)}</title>
        <style>
          * {box-sizing:border-box}
          html {background:#dce7f1;color:#122844;font:95%/1.55 Verdana,Arial,sans-serif}
          body {margin:1rem auto;max-width:56rem;overflow-wrap:anywhere}
          header,main,footer,nav {padding:0 1rem}
          header,article {background:white;border:1px solid #9db2c5;padding:.85rem 1rem}
          header {margin:0 1rem;border-top:4px solid #25568a}
          h1 {font-size:1.35rem;margin:0}
          h2 {margin:1rem 0 0;background:#234b76;color:white;font-size:1rem;padding:.45rem 1rem}
          h3 {margin:0;color:#153e68;font-size:1rem}
          p {margin:.4rem 0}
          time,figcaption {color:#46586c;font-size:.88rem}
          article + article {border-top:0}
          .text {white-space:pre-wrap;margin:.8rem 0 .25rem}
          figure {margin:.75rem 0 0}
          img {max-width:100%;height:auto;max-height:28rem}
          a {color:#0a407c;text-underline-offset:.18em}
          nav,footer {margin:.8rem 0}
          nav a,footer a {display:inline-block;padding:.32rem 0}
          @media (max-width:35rem) {body{margin:.5rem auto}header{margin:0 .45rem}main,nav,footer{padding:0 .45rem}}
          @media print {html {background:white}nav,footer {display:none}article,h2 {break-inside:avoid}h2 {background:none;color:black}}
        </style>
        </head>
        <body id="top">
        <header><h1>#{label(:title)} · #{escape(@name)}</h1>
          <strong>#{escape(@board)}</strong>
          <p>#{label(:privacy)}</p>
          <a href="Start%20here.txt">#{label(:guide)}</a> · <a href="My%20writing.txt">#{label(:text)}</a>
        </header>
        #{nav}#{pagination(page)}<main>
      HTML
    end
  end
end
