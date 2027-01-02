require "json"
require "pathname"

module Rubyboard
  # Only the operator's boot configuration can load Ruby. Database rows
  # may turn a registered extension on or off, never supply a filename.
  module Addons
    ROOT = Pathname.new(__dir__).join("../../addons").expand_path
    SLOTS = %i[forum_tools forum_settings topic_marker topic_tools post_actions
      after_author after_post before_editor footer].freeze
    EVENTS = %i[post_created post_changed post_hidden post_restored post_deleted
      topic_created topic_changed topic_moved topic_deleted replies_moved].freeze
    PAGES = %i[topic_list discussion].freeze
    SLUG = /\A[a-z][a-z0-9-]{1,39}\z/

    class Definition
      attr_reader :key, :root, :manifest, :panel_options, :slots, :route_block, :events
      attr_reader :preparations, :filter_choices, :topic_filter, :settings_path

      def initialize(key, root)
        @key, @root = key.freeze, root
        @manifest = JSON.parse(root.join("manifest.json").read)
        raise ArgumentError, "Add-on directory and manifest slug must agree" unless manifest["slug"] == key
        @slots, @events, @preparations = {}, {}, {}
      end

      def plugin? = manifest["kind"] == "plugin"
      def namespace = key.tr("-", "_")

      def panel(partial, **settings)
        @panel_options = settings.merge(partial: check_partial(partial))
      end

      def slot(name, partial)
        raise ArgumentError, "Unknown board slot" unless SLOTS.include?(name)
        slots[name] = check_partial(partial)
      end

      def prepare(page, &block)
        raise ArgumentError, "Unknown board page" unless PAGES.include?(page) && block
        preparations[page] = block
      end

      def filter_topics(choices, &block)
        unless block && choices.is_a?(Array) && choices.any? &&
            choices.all? { |choice| choice.is_a?(String) && SLUG.match?(choice) }
          raise ArgumentError, "Supply filter choices and a block"
        end
        @filter_choices, @topic_filter = choices.freeze, block
      end

      def settings(path)
        raise ArgumentError, "Use a local add-on path" unless path.match?(%r{\A/[a-z0-9_/-]+\z})
        @settings_path = "/addons/#{key}#{path}".freeze
      end

      def routes(&block)
        @route_block = block
      end

      def on(event, &block)
        raise ArgumentError, "Unknown board event" unless EVENTS.include?(event) && block
        events[event] = block
      end

      def asset(name)
        file = "#{key}/#{name}"
        file if root.join("assets", file).file?
      end

      def register!
        if plugin?
          if panel_options
            BoardPlugin.register(namespace, **panel_options, server_key: key)
          else
            raise ArgumentError, "#{key} has no extension points" unless slots.any? || route_block || events.any?
            BoardPlugin.register(namespace, partial: nil, locations: [], audiences: %w[everyone members], server_key: key)
          end
        elsif panel_options || slots.any? || route_block || events.any? || preparations.any? || topic_filter || settings_path
          raise ArgumentError, "Only plugins may define panels, slots, routes or events"
        end
        BoardExtension.validate_manifest!(manifest, addon: self)
      end

      private

      def check_partial(path)
        raise ArgumentError, "Namespace partials under #{namespace}/" unless path.start_with?("#{namespace}/") &&
          path.match?(%r{\A[a-z0-9_]+(?:/[a-z0-9_]+)+\z})
        path.freeze
      end
    end

    class << self
      def definitions = @definitions ||= {}
      def [](name) = definitions[name]

      def load!(list)
        list.split(",").map(&:strip).uniq.each do |key|
          raise ArgumentError, "Invalid RUBYBOARD_ADDONS entry" unless SLUG.match?(key)
          @loading = key
          file = ROOT.join(key, "addon.rb")
          unless file.file? && file.realpath == file
            raise ArgumentError, "Missing or linked add-on file for #{key}"
          end
          require file.to_s
          raise ArgumentError, "Expected registration for #{key}" unless definitions.key?(key)
        ensure
          @loading = nil
        end
        definitions.freeze
      end

      def register(key)
        raise ArgumentError, "Unexpected add-on registration" unless key == @loading && !definitions.key?(key)
        addon = Definition.new(key, ROOT.join(key))
        yield addon if block_given?
        definitions[key] = addon.freeze
      end

      def install_paths(config)
        definitions.each_value do |addon|
          if addon.plugin?
            %w[controllers models views].each do |folder|
              path = addon.root.join(folder)
              config.paths["app/#{folder}"] << path.to_s if path.directory?
            end
          end
          config.assets.paths << addon.root.join("assets") if addon.root.join("assets").directory?
          config.i18n.load_path += addon.root.glob("locales/*.yml").map(&:to_s)
        end
      end

      # Only report directory names here. Discovery never reads manifests,
      # runs code, or adds to the operator's boot list.
      def available_keys
        return [] unless ROOT.directory?
        ROOT.children.filter_map do |entry|
          key = entry.basename.to_s
          next unless SLUG.match?(key) && !entry.symlink? && entry.directory?
          key if %w[addon.rb manifest.json].all? { |file| entry.join(file).file? && !entry.join(file).symlink? }
        end.sort
      end

      # A callback runs after commit. Its failure must not tell someone to
      # post their reply a second time.
      def publish(event, record)
        definitions.each_value do |addon|
          callback = addon.events[event]
          next unless callback
          Rails.error.handle do
            plugin = BoardExtension.active_addon(addon.key)
            callback.call(record, plugin) if plugin
          end
        end
      end
    end
  end
end
