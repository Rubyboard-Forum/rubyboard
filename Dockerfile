FROM ruby:3.3.14-slim-trixie AS base
WORKDIR /app
ENV BUNDLE_DEPLOYMENT=1 \
    RUBYBOARD_BIND=0.0.0.0 \
    BUNDLE_WITHOUT=development:test \
    BUNDLE_PATH=/usr/local/bundle \
    RUBYBOARD_DATA=/data/board

FROM base AS gems
RUN apt-get update && apt-get install -y --no-install-recommends build-essential pkg-config libyaml-dev libpq-dev \
    && rm -rf /var/lib/apt/lists/*
COPY Gemfile Gemfile.lock .ruby-version ./
RUN gem install --no-document bundler -v 2.5.22 \
    && bundle _2.5.22_ install \
    && rm -rf /usr/local/bundle/cache /usr/local/bundle/ruby/*/cache

FROM base
LABEL org.opencontainers.image.title="RubyBoard" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="0.5.0-beta.2"
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates libvips-tools libyaml-0-2 postgresql-client tzdata \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --system --gid 10001 board \
    && useradd --system --no-create-home --uid 10001 --gid 10001 --home-dir /tmp --shell /usr/sbin/nologin board \
    && install -d -o board -g board -m 0700 /data /app/tmp

COPY --from=gems /usr/local/bundle /usr/local/bundle
# .dockerignore explicitly allows runtime files only.
COPY . .
# Unzip can leave the source directories at 0700. Normalize only the image copy.
RUN chmod -R u=rwX,go=rX . && chmod 0700 tmp && chmod 0555 bin/board bin/rails bin/rake \
    && test -f addons/solved/addon.rb && test -f app/assets/javascripts/reading_place.js \
    && test -f app/views/feeds/show.rss.builder && test -f ops/snapshot_io.rb && test -r LICENSE && test -r editor/NOTICES \
    && test -f app/views/sitemaps/show.xml.builder && test -f public/error-pages.css \
    && test -f app/assets/images/field-book.svg && test -f app/assets/javascripts/theme_editor.js \
    && test -f packages/tactical.zip && test -f packages/vinyl.zip && test -f packages/dial-up.json \
    && test -f public/twemoji/credits.txt && test -f public/twemoji/license
USER 10001:10001
RUN bundle check && vips --version && pg_dump --version && pg_restore --version && psql --version \
    && bundle exec ruby -r./app/models/board_image -e 'Dir.mktmpdir { |dir| file = File.join(dir, "tiny.png"); system("vips", "black", file, "16", "16", exception: true); image = BoardImage.new(File.binread(file)); image.convert(true); image.theme_artwork(32,32) }' \
    && bundle exec ruby -rsqlite3 -e 'SQLite3::Database.new(":memory:").execute("CREATE VIRTUAL TABLE search USING fts5(body)")'
EXPOSE 3000
ENTRYPOINT ["/app/bin/board"]
CMD ["serve"]
