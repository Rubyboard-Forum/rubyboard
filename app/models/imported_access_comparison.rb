# Read-only comparison. The native policy describes the original installation.
# Only ForumAccess determines what the destination actually permits.
class ImportedAccessComparison
  class Incomplete < StandardError; end
  class UnknownReader < StandardError; end
  ACTIONS = %i[view read create_topic reply edit].freeze
  Reader = Data.define(:original_id, :member, :access) do
    def guest? = member.nil?
    def disabled? = !guest? && !access.signed_in?
  end

  Entry = Data.define(:original_id, :forum, :before, :current, :notes, :position) do
    def change(action)
      return :unknown if before[action].nil?
      return :held if current[action].nil?
      return :same if before[action] == current[action]
      current[action] ? :wider : :reduced
    end

    def includes?(filter)
      case filter
      when "all" then true
      when "review" then notes.any? || ACTIONS.any? { |action| change(action) != :same }
      when "wider" then ACTIONS.any? { |action| change(action) == :wider }
      else false
      end
    end
  end

  attr_reader :engine

  # One reader only. Comparing every account belongs to the offline report.
  def self.guest_changes(source)
    comparison = new(source)
    counts = { wider: 0, uncertain: 0, reduced: 0 }
    comparison.entries(comparison.reader("")) do |entry|
      changes = ForumAccess::GUEST_DEFAULT.map { |action| entry.change(action) }
      counts[:wider] += 1 if changes.include?(:wider)
      counts[:reduced] += 1 if changes.include?(:reduced)
      counts[:uncertain] += 1 if changes.include?(:unknown)
    end
    counts
  rescue Incomplete, ActiveRecord::RecordNotFound
    nil
  end

  def family = @engine.sub(/\d+\z/, "")

  def initialize(source, package: nil)
    @source = source
    @receipt = MoveReceipt.find_by!(source: source)
    @engine = @receipt.engine
    raise ActiveRecord::RecordNotFound unless BoardMove::Guide::PROFILES.key?(@engine)
    check @receipt.packaged.is_a?(Hash)
    @forum_map = references("forum", "branch")
    @forums = Forum.where(id: @forum_map.values).order(:id).index_by(&:id)
    check @forums.size == @forum_map.size && @forums.any?
    @member_map = references(%w[author claimed_author], "member")
    @original_ids = @member_map.invert
    check @receipt.table_counts.is_a?(Hash)
    records = evidence
    check_package(package, records) if package
    @policy = interpreter.new(engine: @engine, rows: records, tables: @receipt.table_counts)
  rescue ActiveRecord::Encryption::Errors::Base, JSON::ParserError, BoardMove::Invalid
    raise Incomplete
  end

  def reader(query)
    return guest if query.blank?
    account = if query.match?(/\A#[1-9]\d{0,18}\z/)
      Member.find_by(id: @member_map[query.delete_prefix("#").to_i])
    elsif query.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_.-]{1,23}\z/)
      Member.find_by("LOWER(name) = ?", query.downcase)
    end
    raise UnknownReader unless account && @original_ids.key?(account.id)
    identity = ArchiveIdentity.find_by(member_id: account.id)
    raise UnknownReader unless identity && identity.status != "guest"
    mapped_reader(account, identity)
  end

  def each_reader
    yield guest
    @member_map.values.each_slice(250) do |ids|
      accounts = Member.where(id: ids).index_by(&:id)
      identities = ArchiveIdentity.where(member_id: ids).index_by(&:member_id)
      ids.each do |id|
        check accounts.key?(id) && identities.key?(id)
        next if identities[id].status == "guest"
        yield mapped_reader(accounts[id], identities[id])
      end
    end
  end

  def entries(reader)
    return enum_for(__method__, reader) unless block_given?
    @forum_map.each_with_index do |(id, local_id), position|
      forum = @forums.fetch(local_id)
      original = @policy.rights(member: reader.original_id, forum: id)
      before = original.slice(*ACTIONS)
      check before.size == ACTIONS.size && before.values.all? { |item| [true, false, nil].include?(item) }
      current = ACTIONS.to_h { |action| [action, reader.disabled? ? nil : reader.access.allowed?(forum, action)] }
      yield Entry.new(id, forum, before, current, original.fetch(:notes).uniq, position)
    end
  end

  private

  def guest
    Reader.new(nil, nil, ForumAccess.new(nil))
  end

  def mapped_reader(account, identity)
    refs = ImportReference.where(kind: %w[author claimed_author], local_id: account.id).limit(2).to_a
    ref = refs.first
    check refs.one? && ref.source == @source && ref.original_id == @original_ids.fetch(account.id)
    check identity.claimed_at? == (ref.kind == "claimed_author")
    Reader.new(ref.original_id, account, ForumAccess.new(account))
  end

  def interpreter
    case @engine
    when "mybb18" then BoardMove::MybbAccessPreview
    when "smf20", "smf21" then BoardMove::SmfAccessPreview
    else BoardMove::PhpbbAccessPreview
    end
  end

  def check(condition)
    raise Incomplete unless condition
  end

  def references(kinds, packaged)
    scope = ImportReference.where(source: @source, kind: kinds)
    # A guest post has its own negative author reference. It never names a
    # native account and must not count towards the member inventory.
    scope = scope.where(original_id: 1..) if packaged == "member"
    pairs = scope.order(:original_id).pluck(:original_id, :local_id)
    mapping = pairs.to_h
    check pairs.size == @receipt.packaged.fetch(packaged, 0) && pairs.size == mapping.size
    check mapping.values.uniq.size == pairs.size && pairs.all? { |pair| pair.all? { |id| id.is_a?(Integer) && id.positive? } }
    check ImportReference.where(kind: kinds, local_id: mapping.values).count == pairs.size
    mapping
  end

  def check_package(directory, records)
    package = BoardMove::Package.new(directory)
    position = 0
    package.each do |row|
      next unless BoardMove::AccessRecord.kind?(row)
      check records[position] == row
      position += 1
    end
    check position == records.size && package.approval == @receipt.checksum && package.engine == @engine
  end

  def evidence
    records = []
    remaining = BoardMove::AccessRecord::KINDS.to_h { |kind| [kind, @receipt.packaged.fetch(kind, 0)] }
    check remaining.values.all? { |count| count.is_a?(Integer) && count >= 0 }
    ImportedAccessRecord.where(source: @source).find_each(cursor: %i[position id], order: %i[asc asc], batch_size: 250) do |record|
      row = record.fields
      check row.is_a?(Hash) && row["type"] == record.kind && remaining[record.kind].to_i.positive?
      check record.position == records.length && record.local_forum_id == @forum_map[row["forum"]]
      check record.local_member_id == @member_map[row["member"]]
      remaining[record.kind] -= 1
      records << BoardMove::AccessRecord.validate!(row)
    end
    check remaining.values.all?(&:zero?) && records.any?
    records
  end
end
