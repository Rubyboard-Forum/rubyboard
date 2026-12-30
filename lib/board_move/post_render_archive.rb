module BoardMove
  class PostRenderArchive
    def self.export(package)
      Post.where.not(render_source: nil).select(:id, :render_source, :smileys_enabled, :auto_links_enabled).find_each do |post|
        original = PostRendering.validate!(post.render_source)
        check!(post, original)
        package.add(PostRendering::KIND, post: post.id, source: original)
      end
    end

    # Check every imported switch against the database, including records
    # already written by a resumed staging import.
    def self.verify!(source, settings)
      refs = ImportReference.where(source: source, kind: "post")
      settings.each_slice(250) do |page|
        original = page.to_h
        remapped = refs.where(original_id: original.keys).pluck(:local_id, :original_id).to_h
        rows = Post.where(id: remapped.keys).select(:id, :render_source, :smileys_enabled, :auto_links_enabled).to_a
        raise Invalid, "Missing post for rendering settings" unless rows.size == original.size
        rows.each { |post| check!(post, original.fetch(remapped.fetch(post.id))) }
      end
      settings.size
    end

    def self.check!(post, expected)
      unless post.render_source == expected && PostRendering.switches(expected).all? { |name, value| post[name] == value }
        raise Invalid, "Post rendering settings changed during transfer"
      end
    end
  end
end
