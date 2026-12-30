require "securerandom"

module BoardMove
  # The offline copy gets a new tree. No old forum ID, permission grant or
  # password is re-used. The operator must explicitly grant access afterwards.
  class NativeTree
    attr_reader :protected_forums

    def initialize(db, engine)
      @db, @engine = db, engine
      @sections, @children, @created = {}, Hash.new { |hash, key| hash[key] = [] }, {}
      @order = 0
      @protected_forums = []
    end

    def add(row)
      id = row.fetch("id")
      raise Invalid, "Invalid tree ID" unless id.is_a?(Integer) && id.positive?
      if row["type"] == "section"
        raise Invalid, "Duplicate category" if @sections.key?(id)
        @sections[id] = row
      else
        @children[[row.fetch("section"), row.fetch("parent")]] << row
      end
    end

    def create(names)
      @names = names
      @cursor = @db.query("SELECT MAX(right_id) FROM {prefix}forums").rows.first.first.to_i if phpbb?
      ordered(@sections.values).each do |section|
        key = section.fetch("id")
        id = category(section)
        @protected_forums << id unless smf?
        append_children(key, 0, smf? ? 0 : id, id, 0, [id])
        finish(id) if phpbb?
      end
      raise Invalid, "Missing, duplicate or cyclic forum" unless @children.empty? && @created.keys.sort == names.keys.sort
      @created
    end

    private

    def smf? = @engine.start_with?("smf")
    def phpbb? = @engine.start_with?("phpbb")
    def ordered(rows) = rows.sort_by { |row| [row.fetch("position"), row.fetch("id")] }

    def category(row)
      if smf?
        fields = { name: CGI.escapeHTML(row.fetch("name")), cat_order: (@order += 1) }
        fields[:description] = "" if @engine == "smf21"
        @db.insert("categories", fields)
      else
        create_forum(row.fetch("name"), "", 0, [], category: true)
      end
    end

    def append_children(section, old_parent, parent, category, level, path)
      raise Invalid, "Hierarchy exceeds 128 levels" if level > 128
      ordered(@children.delete([section, old_parent]) || []).each do |row|
        id = row.fetch("id")
        raise Invalid, "Duplicate forum" if @created.key?(id)
        name, description = @names.fetch(id), row.fetch("description")
        native = if smf?
          @db.insert("boards", id_cat: category, id_parent: parent, child_level: level, board_order: (@order += 1),
            name: CGI.escapeHTML(name), description: CGI.escapeHTML(description), member_groups: "")
        else
          create_forum(name, description, parent, path, category: false)
        end
        @created[id] = native
        @protected_forums << native
        append_children(section, id, native, category, level + 1, path + [native])
        finish(native) if phpbb?
      end
    end

    def create_forum(name, description, parent, path, category:)
      if phpbb?
        fields = forum_password_fields("forum_password")
        @db.insert("forums", parent_id: parent, left_id: (@cursor += 1), forum_name: CGI.escapeHTML(name),
          forum_type: category ? 0 : 1, forum_desc: CGI.escapeHTML(description), forum_parents: "",
          forum_rules: "", forum_status: 1, **fields)
      else
        fields = forum_password_fields("password")
        # A stock MyBB recount ignores a discussion branch unless these
        # flags are enabled, even when it contains approved posts.
        unless category
          %w[usepostcounts usethreadcounts].each do |column|
            fields[column.to_sym] = 1 if @forum_columns.include?(column)
          end
        end
        id = @db.insert("forums", pid: parent, name: mybb_text(name), type: category ? "c" : "f",
          active: 0, open: 0, description: mybb_text(description), disporder: (@order += 1),
          allowhtml: 0, allowmycode: 0, parentlist: "", rules: "", **fields)
        @db.update("forums", "fid", id, parentlist: (path + [id]).join(","))
        id
      end
    end

    # In addition to explicit ACL denies where the schema has those tables,
    # hold every new forum with an unknown secret until the owner clears it.
    # phpBB accepts stored legacy hexadecimal password hashes; MyBB stores its
    # forum password directly. Neither value has a usable disclosed password.
    def forum_password_fields(column)
      @forum_columns ||= @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}forums'").rows.map(&:first)
      raise Invalid, "Missing forum password field" unless @forum_columns.include?(column)
      { column.to_sym => SecureRandom.hex(16) }
    end

    # MyBB preserves decimal entities in both category and forum lists.
    def mybb_text(value)
      value.gsub(/[&<>"']/) { |character| "&##{character.ord};" }
    end

    def finish(id)
      @db.update("forums", "forum_id", id, right_id: (@cursor += 1))
    end
  end
end
