# Enable only the old board mounted at the site root. The source namespace
# comes from the operator. URL parameters never select a different import.
class LegacyLink
  NUMBER = /\A[1-9]\d{0,18}\z/
  OFFSET = /\A(?:0|[1-9]\d{0,18})\z/

  def self.resolve(path, query, setting: ENV["RUBYBOARD_LEGACY_SOURCE"])
    engine, source = setting.to_s.split(":", 2)
    raise ActiveRecord::RecordNotFound unless /\A[a-z0-9][a-z0-9_-]{0,39}\z/.match?(source.to_s)
    kind, id = new(query).resolve(engine, path)
    raise ActiveRecord::RecordNotFound unless NUMBER.match?(id.to_s) && id.to_i < 2**63
    if kind == "file"
      rows = ImportReference.where(source: source, kind: %w[attachment image], original_id: id).limit(2).to_a
      raise ActiveRecord::RecordNotFound unless rows.size == 1
      rows.first
    else
      LegacyAlias.resolve!(source: source, kind: kind, original_id: id)
    end
  end

  def initialize(query)
    raise ActiveRecord::RecordNotFound unless query.values.all? { |value| value.is_a?(String) && value.ascii_only? }
    @query = query
  end

  def resolve(engine, path)
    case [engine, path]
    when ["phpbb", "/viewforum.php"]
      parameters!("f", "start")
      ["forum", @query["f"]]
    when ["phpbb", "/viewtopic.php"]
      parameters!("f", "t", "p", "start")
      discussion("p", "t")
    when ["phpbb", "/download/file.php"] then file("id")
    when ["mybb", "/attachment.php"] then file("aid")
    when ["mybb", "/forumdisplay.php"]
      parameters!("fid", "page")
      ["forum", @query["fid"]]
    when ["mybb", "/showthread.php"]
      parameters!("tid", "pid", "page", "action")
      raise ActiveRecord::RecordNotFound if (@query.keys & %w[pid page action]).size > 1
      raise ActiveRecord::RecordNotFound if @query.key?("action") && !%w[newpost lastpost].include?(@query["action"])
      discussion("pid", "tid")
    when ["smf", "/index.php"] then smf
    else raise ActiveRecord::RecordNotFound
    end
  end

  private

  def parameters!(*allowed)
    raise ActiveRecord::RecordNotFound unless (@query.keys - allowed).empty?
    @query.each do |name, value|
      next if %w[action topic board].include?(name)
      pattern = name == "start" ? OFFSET : NUMBER
      raise ActiveRecord::RecordNotFound unless pattern.match?(value) && value.to_i < 2**63
    end
  end

  def file(key)
    parameters!(key)
    ["file", @query[key]]
  end

  def discussion(post, topic)
    @query.key?(post) ? ["post", @query[post]] : ["topic", @query[topic]]
  end

  def smf
    if @query.key?("action")
      parameters!("action", "topic", "attach")
      raise ActiveRecord::RecordNotFound unless @query["action"] == "dlattach"
      raise ActiveRecord::RecordNotFound if @query.key?("topic") && !/\A[1-9]\d{0,18}(?:\.0)?\z/.match?(@query["topic"])
      return ["file", @query["attach"]]
    end
    if @query.key?("msg")
      parameters!("msg")
      ["post", @query["msg"]]
    elsif @query.key?("topic")
      parameters!("topic")
      match = /\A([1-9]\d{0,18})(?:\.(?:msg([1-9]\d{0,18})|\d{1,19}|new))?\z/.match(@query["topic"])
      raise ActiveRecord::RecordNotFound unless match && match[1].to_i < 2**63
      match[2] ? ["post", match[2]] : ["topic", match[1]]
    else
      parameters!("board")
      ["forum", @query["board"].to_s[/\A([1-9]\d{0,18})(?:\.\d{1,19})?\z/, 1]]
    end
  end
end
